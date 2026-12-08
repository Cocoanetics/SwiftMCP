#if Client
import Foundation

/// The modern (`2026-07-28`) request path: per-request `_meta` and the redundant
/// HTTP headers. Every request flows through ``send(_:)``, which applies this
/// once ``negotiatedEra`` is ``MCPClientEra/modern``; legacy connections are
/// untouched.
extension MCPServerProxy {
    /// `message` with the reserved `_meta` keys injected: user `meta` and any
    /// `progressToken` first, then the protocol version, client identity and
    /// capabilities (and the log level when configured), which always win.
    internal func injectingModernMeta(into message: JSONRPCMessage) -> JSONRPCMessage {
        guard let modernProtocolVersion else {
            return message
        }
        switch message {
        case .request(let request) where request.method != "initialize":
            return .request(
                id: request.id,
                method: request.method,
                params: modernParams(request.params, version: modernProtocolVersion)
            )
        case .notification(let notification) where notification.method != "notifications/initialized":
            return .notification(
                method: notification.method,
                params: modernParams(notification.params, version: modernProtocolVersion)
            )
        default:
            return message
        }
    }

    private func modernParams(_ params: JSONValue?, version: String) -> JSONValue {
        var dictionary = params?.dictionaryValue ?? [:]
        var requestMeta = meta
        requestMeta.merge(dictionary["_meta"]?.dictionaryValue ?? [:]) { _, new in new }
        requestMeta[MCPMetaKey.protocolVersion] = .string(version)
        requestMeta[MCPMetaKey.clientInfo] = .object([
            "name": .string(clientIdentity.name),
            "version": .string(clientIdentity.version)
        ])
        requestMeta[MCPMetaKey.clientCapabilities] = .object(modernClientCapabilities())
        if let requestLogLevel {
            requestMeta[MCPMetaKey.logLevel] = .string(requestLogLevel.rawValue)
        }
        dictionary["_meta"] = .object(requestMeta)
        return .object(dictionary)
    }

    /// The capabilities declared on every modern request: the notification
    /// capabilities plus whatever the input handler can answer (MRTR).
    internal func modernClientCapabilities() -> JSONDictionary {
        var capabilities = buildClientCapabilities()
        for method in inputHandler?.supportedMethods ?? [] {
            switch method {
            case "elicitation/create": capabilities["elicitation"] = .object([:])
            case "sampling/createMessage": capabilities["sampling"] = .object([:])
            case "roots/list": capabilities["roots"] = .object(capabilities["roots"]?.dictionaryValue ?? [:])
            default: break
            }
        }
        return capabilities
    }

    /// The required modern headers for an already-modernized `message`:
    /// `Mcp-Method`, `Mcp-Name` (`tools/call`, `prompts/get`, `resources/read`
    /// and the `events/*` requests that name an event) and a `Mcp-Param-{name}`
    /// per mirrored tool or event argument. (`MCP-Protocol-Version`
    /// is applied with the other transport headers.)
    internal func modernRequestHeaders(for message: JSONRPCMessage) async throws -> [String: String] {
        let method: String
        let params: JSONValue?
        switch message {
        case .request(let request):
            (method, params) = (request.method, request.params)
        case .notification(let notification):
            (method, params) = (notification.method, notification.params)
        default:
            return [:]
        }

        var headers = ["Mcp-Method": method]
        headers["Mcp-Name"] = Self.nameHeader(for: method, params: params)

        if let name = params?["name"]?.stringValue,
           let arguments = params?["arguments"]?.dictionaryValue, !arguments.isEmpty {
            for (parameter, suffix) in try await mirroredParameters(for: method, name: name) {
                if let value = arguments[parameter], let encoded = MCPParamHeader.encode(value) {
                    headers["Mcp-Param-\(suffix)"] = encoded
                }
            }
        }
        return headers
    }

    /// The `Mcp-Name` value of `method`: `params.name` for `tools/call`,
    /// `prompts/get` and the event-naming `events/*` requests, `params.uri` for
    /// `resources/read`.
    private static func nameHeader(for method: String, params: JSONValue?) -> String? {
        switch method {
        case "tools/call", "prompts/get":
            return params?["name"]?.stringValue
        case "resources/read":
            return params?["uri"]?.stringValue
        default:
            return MCPEventsExtension.namedMethods.contains(method) ? params?["name"]?.stringValue : nil
        }
    }

    /// `parameter name → header suffix` for the tool or event that `method` names.
    private func mirroredParameters(for method: String, name: String) async throws -> [String: String] {
        if method == "tools/call" {
            return try await mirroredParameters(forTool: name)
        }
        if MCPEventsExtension.namedMethods.contains(method) {
            return try await mirroredParameters(forEvent: name)
        }
        return [:]
    }

    /// `parameter name → header suffix` for `tool`, loading the tools list once
    /// when it is not known yet.
    private func mirroredParameters(forTool tool: String) async throws -> [String: String] {
        if headerParameters == nil {
            let result = try await requestResult(method: "tools/list")
            recordHeaderParameters(from: result)
        }
        return headerParameters?[tool] ?? [:]
    }

    /// Most `events/list` pages read to fill the event-header cache.
    internal static let maxEventListPages = 100

    /// `parameter name → header suffix` for event type `event`, loading every
    /// `events/list` page once when it is not known yet. Throws when the server
    /// repeats a cursor or exceeds ``maxEventListPages``.
    private func mirroredParameters(forEvent event: String) async throws -> [String: String] {
        if eventHeaderParameters == nil {
            var pages: [JSONDictionary] = []
            var seenCursors: Set<String> = []
            var cursor: String?
            repeat {
                guard pages.count < Self.maxEventListPages else {
                    throw MCPServerProxyError.communicationError(
                        "events/list returned more than \(Self.maxEventListPages) pages"
                    )
                }
                let result = try await requestResult(
                    method: MCPEventsExtension.listMethod,
                    params: cursor.map { ["cursor": .string($0)] }
                )
                pages.append(result)
                cursor = result["nextCursor"]?.stringValue
                if let cursor, !seenCursors.insert(cursor).inserted {
                    throw MCPServerProxyError.communicationError("events/list repeated cursor \(cursor)")
                }
            } while cursor != nil
            recordEventHeaderParameters(from: pages)
        }
        return eventHeaderParameters?[event] ?? [:]
    }

    /// Records the `x-mcp-header` annotations of a raw `tools/list` result. The
    /// annotation is `true` (header named after the parameter) or a string (the
    /// header name suffix).
    internal func recordHeaderParameters(from toolsListResult: JSONDictionary) {
        headerParameters = Self.headerAnnotations(in: toolsListResult["tools"]?.arrayValue ?? [])
    }

    /// Records the `x-mcp-header` annotations of a complete raw `events/list`
    /// listing (every page), replacing what was known.
    internal func recordEventHeaderParameters(from eventsListPages: [JSONDictionary]) {
        eventHeaderParameters = Self.headerAnnotations(
            in: eventsListPages.flatMap { $0["events"]?.arrayValue ?? [] }
        )
    }

    /// `name → (parameter → header suffix)` for tool or event definitions.
    private static func headerAnnotations(in definitions: [JSONValue]) -> [String: [String: String]] {
        var parameters: [String: [String: String]] = [:]
        for definition in definitions {
            guard let name = definition["name"]?.stringValue,
                  let properties = definition["inputSchema"]?["properties"]?.dictionaryValue else {
                continue
            }
            for (parameter, schema) in properties {
                if schema["x-mcp-header"]?.boolValue == true {
                    parameters[name, default: [:]][parameter] = parameter
                } else if let suffix = schema["x-mcp-header"]?.stringValue {
                    parameters[name, default: [:]][parameter] = suffix
                }
            }
        }
        return parameters
    }

    /// Maps the modern-only protocol errors to typed ones; other codes pass through.
    internal func typedModernError(_ error: JSONRPCError) -> MCPServerProxyError? {
        guard negotiatedEra == .modern else {
            return nil
        }
        switch error.code {
        case -32022:
            let supported = error.data?["supported"]?.arrayValue?.compactMap { $0.stringValue } ?? []
            return .unsupportedProtocolVersion(supported: supported)
        case -32004:
            // Draft compatibility: this implementation-defined code identifies
            // a version error only when it carries the draft's version data.
            guard let versions = error.data?["supported"]?.arrayValue,
                  versions.allSatisfy({ $0.stringValue != nil }),
                  error.data?["requested"]?.stringValue != nil else {
                return nil
            }
            return .unsupportedProtocolVersion(supported: versions.compactMap { $0.stringValue })
        case -32001:
            return .headerMismatch(error.message)
        case -32026:
            return .unsupported(feature: error.data?["feature"]?.stringValue, value: error.data?["value"])
        default:
            return nil
        }
    }
}
#endif
