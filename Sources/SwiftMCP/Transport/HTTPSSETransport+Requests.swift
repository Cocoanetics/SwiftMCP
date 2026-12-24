//
//  HTTPSSETransport+Requests.swift
//  SwiftMCP
//
//  Reading an inbound request: its header fields and URI, and what of it reaches
//  server code. NIO-free, shared by every adapter.
//

#if Server
import Foundation
import HTTPTypes

extension HTTPSSETransport {
    /// The default of ``exposedRequestHeaders``: the request's way through proxies
    /// (`Forwarded`, `X-Forwarded-For`, `X-Forwarded-Host`, `X-Forwarded-Port`,
    /// `X-Forwarded-Proto`, `X-Real-IP`, `Via`), its client and target (`User-Agent`,
    /// `Origin`, `Host`) and the identifiers that correlate logs (`X-Request-ID`,
    /// `Traceparent`, `Tracestate`).
    public static let defaultExposedRequestHeaders = Set([
        "Forwarded", "X-Forwarded-For", "X-Forwarded-Host", "X-Forwarded-Port", "X-Forwarded-Proto",
        "X-Real-IP", "Via", "User-Agent", "Origin", "Host", "X-Request-ID", "Traceparent", "Tracestate"
    ].map { HTTPField.Name($0)! })

    /// Credentials that never reach server code, not even when ``exposedRequestHeaders``
    /// names them. Knowing the session ID is enough to send requests in a session.
    static let withheldRequestHeaders: Set<HTTPField.Name> = [
        .authorization, .proxyAuthorization, .cookie, .mcpSessionID
    ]

    /// What the messages in `request` get to tell server code about it.
    func origin<Body: Sendable>(of request: HTTPRouteRequest<Body>) -> HTTPRequestOrigin {
        let headers = request.headerFields.filter {
            exposedRequestHeaders.contains($0.name) && !Self.withheldRequestHeaders.contains($0.name)
        }
        return HTTPRequestOrigin(headers: headers, peerAddress: request.peerAddress)
    }

    /// The request's header fields, re-exposing the `Host` header that the HTTP/1
    /// codec lifts into the `:authority` pseudo-header, so routes that read
    /// `header("Host")` keep working.
    static func requestHeaderFields(from request: HTTPRequest) -> HTTPFields {
        var fields = request.headerFields
        // `HTTPField.Name.host` is unavailable (HTTP/2 maps Host to `:authority`),
        // so reconstruct the literal `Host` field name to re-expose it.
        let hostName = HTTPField.Name("Host")!
        if let authority = request.authority, fields[hostName] == nil {
            fields[hostName] = authority
        }
        return fields
    }

    /// Split a URI into its path and decoded query parameters.
    static func parseURI(_ uri: String) -> (path: String, queryParams: [(String, String)]) {
        guard let questionMark = uri.firstIndex(of: "?") else {
            return (uri, [])
        }
        let path = String(uri[..<questionMark])
        let queryString = String(uri[uri.index(after: questionMark)...])
        let queryParams = queryString.split(separator: "&").compactMap { pair -> (String, String)? in
            let parts = pair.split(separator: "=", maxSplits: 1)
            guard let key = parts.first.flatMap({ String($0).removingPercentEncoding }) else { return nil }
            let value = parts.count > 1 ? (String(parts[1]).removingPercentEncoding ?? "") : ""
            return (key, value)
        }
        return (path, queryParams)
    }
}
#endif
