//
//  LineDispatch.swift
//  SwiftMCP
//
//  Routing of newline-delimited JSON-RPC lines, shared by the connection-oriented
//  server transports (`TCPBonjourTransport`, `UnixSocketTransport`): one session per
//  connection, cancellations first, and the same initialize/batch gate in both the
//  server-coupled and the decoupled mode.
//

#if Server
import Foundation
import Logging

enum LineDispatch {
    /// Splits out `notifications/cancelled` lines, preserving relative order
    /// within each partition. The substring test is only a cheap pre-filter;
    /// a line moves only when it actually decodes to that lone notification.
    ///
    /// Cancellation notifications go first: coalesced into the same read as
    /// the request they name (one client flush, a single 64 KB read), they would
    /// otherwise wait in a sequential loop behind that request's completion and
    /// cancel nothing. Handled first, the session retains them until the request
    /// registers and cancels it on the spot.
    static func partitionCancellations(_ lines: [String]) -> (cancellations: [String], rest: [String]) {
        var cancellations: [String] = []
        var rest: [String] = []
        for line in lines {
            if line.contains("notifications/cancelled"),
               let data = line.data(using: .utf8),
               let messages = try? JSONRPCMessage.decodeMessages(from: data),
               messages.count == 1,
               case .notification(let notification) = messages[0],
               notification.method == "notifications/cancelled" {
                cancellations.append(line)
            } else {
                rest.append(line)
            }
        }
        return (cancellations, rest)
    }

    /// Where a decoded line goes, and how its replies get back to the client.
    ///
    /// `@unchecked` because ``MCPServer`` is not `Sendable`: the route carries the
    /// server-coupled transport's own server, which that transport (itself
    /// `@unchecked Sendable`) already shares across its connection tasks.
    struct Route: @unchecked Sendable {
        /// The dispatcher `serve(over:)` connected, in the decoupled mode.
        let dispatcher: (any MCPDispatcher)?
        /// The transport's own server, in the server-coupled mode.
        let server: (any MCPServer)?
        let logger: Logger
        /// Names the transport in log lines: "TCP", "Unix socket".
        let label: String
        /// Writes replies to the session's connection; called with
        /// `Session.current` bound.
        let reply: @Sendable ([JSONRPCMessage]) async throws -> Void
    }

    /// Decodes one newline-delimited line and routes it. The session is bound as
    /// `Session.current` for the duration, so a tool's outbound (responses,
    /// notifications, mid-call `sampling`/`elicitation` requests) flows back over
    /// the session's connection.
    static func handle(_ line: String, session: Session, route: Route) async {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = line.data(using: .utf8) else {
            return
        }

        route.logger.trace("\(route.label) IN:\n\n\(line.redactedMessage)")

        await session.work { _ in
            do {
                let messages = try JSONRPCMessage.decodeMessages(from: data)
                await session.setAwaitsFirstMessage(false)
                if let dispatcher = route.dispatcher {
                    try await dispatch(messages, through: dispatcher, route: route)
                } else {
                    try await dispatchCoupled(messages, data: data, session: session, route: route)
                }
            } catch {
                route.logger.error("Error decoding \(route.label) message: \(error)")
            }
        }
    }

    /// Decoupled dispatch: the gate and dispatch live behind the
    /// ``MCPDispatcher``. Calls `handle` for a single message or a batch, then
    /// writes any reply back.
    private static func dispatch(
        _ messages: [JSONRPCMessage],
        through dispatcher: any MCPDispatcher,
        route: Route
    ) async throws {
        let replies: [JSONRPCMessage]
        if messages.count == 1 {
            if let reply = await dispatcher.handle(messages[0]) {
                replies = [reply]
            } else {
                replies = []
            }
        } else {
            replies = await dispatcher.handle(messages)
        }
        guard !replies.isEmpty else { return }
        try await route.reply(replies)
    }

    /// Server-coupled dispatch: apply the inline gate, then process through the
    /// transport's own server.
    private static func dispatchCoupled(
        _ messages: [JSONRPCMessage],
        data: Data,
        session: Session,
        route: Route
    ) async throws {
        if await SessionInitializationGate.shouldReject(messages, for: session) {
            route.logger.warning("Rejected \(route.label) request before initialize (\(session.id.abbreviated))")
            let rejections = SessionInitializationGate.rejectionResponses(for: messages)
            if !rejections.isEmpty {
                try await route.reply(rejections)
            }
            return
        }

        let batchVersion = await JSONRPCMessage.batchingVersion(for: messages, session: session)
        if JSONRPCMessage.batchingRejected(body: data, version: batchVersion) {
            route.logger.warning(
                "Rejected \(route.label) batch on protocol version \(batchVersion) (\(session.id.abbreviated))")
            try await route.reply([JSONRPCMessage.batchingRejectionResponse(version: batchVersion)])
            return
        }

        guard let server = route.server else { return }
        let responses = await server.processBatch(messages)
        guard !responses.isEmpty else { return }
        try await route.reply(responses)
    }
}
#endif
