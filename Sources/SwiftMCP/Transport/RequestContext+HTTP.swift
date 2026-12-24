//
//  RequestContext+HTTP.swift
//  SwiftMCP
//
//  What a message's context tells about the HTTP request it arrived in.
//

import HTTPTypes

extension RequestContext {
    /// The header fields of the HTTP request this message arrived in; `nil` when it
    /// arrived over any other transport.
    ///
    /// They belong to this one request, not to the session: requests of one session
    /// that run at the same time each see their own.
    ///
    /// Only the fields in ``HTTPSSETransport/exposedRequestHeaders`` are included, by
    /// default ``HTTPSSETransport/defaultExposedRequestHeaders``, so that they can be
    /// logged. `Authorization`, `Proxy-Authorization`, `Cookie` and `Mcp-Session-Id`
    /// never are.
    ///
    /// - Important: Any client can send `X-Forwarded-For` and the like. They are only
    ///   trustworthy when a proxy you trust has set them, that is when
    ///   ``peerAddress`` is the address of that proxy. Even then a proxy that appends
    ///   to a list, like nginx with `$proxy_add_x_forwarded_for`, vouches for the last
    ///   entry only: those before it are what the client sent. Use them for logging,
    ///   not to authorize a request.
    ///
    /// ```swift
    /// // nginx runs on this machine and forwards to the server.
    /// func clientAddress(of context: RequestContext) -> String? {
    ///     guard let peer = context.peerAddress, ["127.0.0.1", "::1"].contains(peer),
    ///           let forwarded = context.httpHeader("X-Forwarded-For") else {
    ///         return context.peerAddress
    ///     }
    ///     return forwarded.split(separator: ",").last?.trimmingCharacters(in: .whitespaces)
    /// }
    /// ```
    public var httpHeaders: HTTPFields? { httpOrigin?.headers }

    /// The numeric IP address at the other end of the TCP connection that carried the
    /// HTTP request this message arrived in, for example `127.0.0.1` or `::1`.
    ///
    /// Behind a reverse proxy this is the proxy, not the client. An IPv4 peer of an
    /// IPv6 listener has its plain IPv4 address, not the `::ffff:` form. `nil` when the
    /// message arrived over any other transport, or through an HTTP adapter without
    /// TCP connections, such as ``InMemoryHTTPServerAdapter``.
    public var peerAddress: String? { httpOrigin?.peerAddress }

    /// The value of the field `name` (case-insensitive) in ``httpHeaders``, or `nil`
    /// if the request did not have it or it is not exposed. The values of a repeated
    /// field are joined with commas.
    public func httpHeader(_ name: String) -> String? {
        HTTPField.Name(name).flatMap { httpHeaders?[$0] }
    }
}
