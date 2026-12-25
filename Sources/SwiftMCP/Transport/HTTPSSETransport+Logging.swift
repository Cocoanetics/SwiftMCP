//
//  HTTPSSETransport+Logging.swift
//  SwiftMCP
//
//  What the server's owner decides about the log of the HTTP messages. NIO-free, for
//  every adapter that writes one.
//

#if Server
import Foundation
import HTTPTypes

extension HTTPSSETransport {
    /// Further header fields, of requests and responses, whose values the log leaves out.
    ///
    /// At `trace` the transport logs whole HTTP messages. Name every header here that
    /// authenticates a client and that the log does not leave out anyway: `Authorization`,
    /// `Proxy-Authorization`, `Cookie`, `Set-Cookie`, and headers with `api-key`, `apikey`,
    /// `token`, `secret` or `password` in their name. Of `Mcp-Session-Id` the log shows eight
    /// characters.
    ///
    /// This changes only the log. Server code can still read a field that is also in
    /// ``exposedRequestHeaders``. A name that is added while the server runs counts from the
    /// next message on, also on the connections that are already open.
    public var redactedLogHeaders: Set<HTTPField.Name> {
        get { logRedaction.headers }
        set { logRedaction.headers = newValue }
    }
}

/// The header fields whose values the log leaves out. The server's owner can change them while
/// the event loops of the connections read them.
final class HTTPLogRedaction: @unchecked Sendable {
    private let lock = NSLock()
    private var names: Set<HTTPField.Name> = []

    var headers: Set<HTTPField.Name> {
        get { lock.withLock { names } }
        set { lock.withLock { names = newValue } }
    }
}
#endif
