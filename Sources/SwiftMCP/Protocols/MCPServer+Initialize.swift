import Foundation

// MARK: - Initialize / Ping
public extension MCPServer {
    /**
     Handles an initialization request from the client.

     This processes the client capabilities and client info, stores them in the current session,
     then creates and returns an initialization response.

     - Parameter request: The initialization request data
     - Returns: A JSON-RPC message containing the initialization response
     */
    internal func handleInitializeRequest(
        _ request: JSONRPCMessage.JSONRPCRequestData
    ) async -> JSONRPCMessage? {
        await Session.current?.markInitializeRequestReceived()
        // MCP lifecycle negotiation: echo the requested revision when
        // `initialize` can negotiate it, otherwise respond with the latest
        // legacy revision — never reject the handshake. The modern revision is
        // not negotiable here (it has no `initialize`), so it also yields
        // `latest`. A client that proposed something we don't know (typically
        // a newer revision) then decides whether it can speak our latest.
        // Absent any proposal we assume our latest.
        let requestedProtocolVersion = request.params?["protocolVersion"]?.stringValue
            ?? MCPProtocolVersion.latest
        let negotiatedProtocolVersion = MCPProtocolVersion.legacySupported.contains(requestedProtocolVersion)
            ? requestedProtocolVersion
            : MCPProtocolVersion.latest
        await Session.current?.setNegotiatedProtocolVersion(negotiatedProtocolVersion)
        await extractAndStoreCapabilities(request)
        await extractAndStoreClientInfo(request)
        // Extract and store authentication metadata from _meta
        if let meta = RequestContext.current?.meta {
            if let accessToken = meta.accessToken {
                await Session.current?.setAccessToken(accessToken)
            }
        }

        return await createInitializeResponse(id: request.id, protocolVersion: negotiatedProtocolVersion)
    }

    internal func extractAndStoreCapabilities(_ request: JSONRPCMessage.JSONRPCRequestData) async {
        if let params = request.params,
           let capabilitiesValue = params["capabilities"],
           let clientCapabilities: ClientCapabilities = try? capabilitiesValue.decoded(ClientCapabilities.self) {
            if let session = Session.current {
                await session.setClientCapabilities(clientCapabilities)
            }
        }
    }

    internal func extractAndStoreClientInfo(_ request: JSONRPCMessage.JSONRPCRequestData) async {
        if let params = request.params,
           let clientInfoValue = params["clientInfo"],
           let clientInfo: Implementation = try? clientInfoValue.decoded(Implementation.self) {
            if let session = Session.current {
                await session.setClientInfo(clientInfo)
            }
        }
    }

    /**
     Creates an initialization response for the server.

     The response includes:
     - Protocol version
     - Server capabilities
     - Server information

     - Parameter id: The request ID to include in the response
     - Returns: A JSON-RPC message containing the initialization response
     */
    func createInitializeResponse(
        id: JSONRPCID,
        protocolVersion: String = MCPProtocolVersion.latest
    ) async -> JSONRPCMessage {
        var capabilities = await buildServerCapabilities()

        // Legacy webhook Events are opt-in. The extension advertisement is
        // retained only for modern discovery; legacy clients use the top-level field.
        if !allowsLegacyEvents {
            capabilities.events = nil
        }
        capabilities.extensions?[MCPEventsExtension.identifier] = nil
        if capabilities.extensions?.isEmpty == true {
            capabilities.extensions = nil
        }

        // `title` / `icons` / `websiteUrl` are richer serverInfo identity fields
        // introduced in 2025-06-18; include them only for clients negotiating
        // that revision or later (they share the `.titleField` gate).
        let includeRichIdentity = MCPProtocolVersion.profile(for: protocolVersion)?.has(.titleField) ?? false
        let serverInfo = buildServerInfo(includeRichIdentity: includeRichIdentity)

        let result = InitializeResult(
            protocolVersion: protocolVersion,
            capabilities: capabilities,
            serverInfo: serverInfo,
            instructions: serverInstructions
        )

        do {
            let resultDict = try JSONDictionary(encoding: result)
            return JSONRPCMessage.response(id: id, result: .object(resultDict))
        } catch {
            // Fallback to empty response if encoding fails
            return JSONRPCMessage.response(id: id, result: [:])
        }
    }

    /// Builds the `ServerCapabilities` advertised in an initialize response, only
    /// flagging tools/resources/prompts when there is actual content to expose.
    internal func buildServerCapabilities() async -> ServerCapabilities {
        var capabilities = ServerCapabilities()

        // Advertise tools/resources/prompts capabilities only when there is
        // actual content to expose. Every `@MCPServer` now unconditionally
        // conforms to all three `*Providing` protocols (so `@MCPExtension`
        // contributions of any kind can land at runtime), so conformance
        // alone is no longer a meaningful signal — a server with no local
        // declarations and no registered extensions would otherwise claim
        // capabilities it can't actually fulfill.
        if let toolProvider = self as? MCPToolProviding,
           !(await toolProvider.mcpToolMetadata).isEmpty {
            capabilities.tools = .init(listChanged: true)
        }

        if let resourceProvider = self as? MCPResourceProviding,
           await resourceProvider.exposesResources {
            capabilities.resources = .init(subscribe: true, listChanged: true)
        }

        if let promptProvider = self as? MCPPromptProviding,
           !(await promptProvider.mcpPromptMetadata).isEmpty {
            capabilities.prompts = .init(listChanged: true)
        }

        if self is MCPLoggingProviding {
            capabilities.logging = .init(enabled: true)
        }

        // Advertise completion support
        capabilities.completions = .object([:])

        // Official Tasks extension: advertise only when at least one tool opts in.
        var extensions: JSONDictionary = [:]
        if await serverAdvertisesTasksExtension() {
            extensions[MCPTasksExtension.identifier] = MCPTasksExtension.capability
        }

        // MCP Events extension: advertise only when at least one event is declared.
        if await serverDeclaresEvents() {
            capabilities.events = [:]
            extensions[MCPEventsExtension.identifier] = MCPEventsExtension.capability
        }

        if !extensions.isEmpty {
            capabilities.extensions = extensions
        }

        return capabilities
    }

    /**
     Creates a ping response with empty result.

     - Parameter id: The request ID to include in the response
     - Returns: A JSON-RPC response for ping
     */
    func createPingResponse(id: JSONRPCID) -> JSONRPCMessage {
        return JSONRPCMessage.response(id: id, result: [:])
    }
}
