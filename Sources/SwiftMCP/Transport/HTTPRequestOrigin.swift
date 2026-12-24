//
//  HTTPRequestOrigin.swift
//  SwiftMCP
//
//  Core, not behind the `Server` trait: `RequestContext` carries it, and
//  `RequestContext` compiles in every configuration.
//

import HTTPTypes

/// What server code may learn about the HTTP request a JSON-RPC message arrived in.
struct HTTPRequestOrigin: Sendable {
    /// The request's header fields, already without those server code must not see.
    let headers: HTTPFields

    /// The numeric IP address at the other end of the TCP connection, where known.
    let peerAddress: String?

    /// The HTTP request whose messages are being dispatched.
    ///
    /// ``HTTPSSETransport`` binds it around the dispatch, each message's
    /// ``RequestContext`` takes it over, and ``RequestContext/work(_:)`` ends the
    /// binding. Handlers therefore run without it: a server that a tool starts in
    /// this process inherits the tool's task-locals, and must not take its own
    /// messages for a part of this request.
    @TaskLocal static var current: HTTPRequestOrigin?
}
