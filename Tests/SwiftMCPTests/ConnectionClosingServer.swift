#if Client && Server && canImport(Darwin)
import Darwin
import Foundation
@testable import SwiftMCP

/// A minimal MCP server on kept-alive loopback connections that can close them
/// under a request.
///
/// ``closeConnections(after:)`` marks every connection accepted so far: each is
/// closed, unanswered, when its next request arrives. A client meets that when
/// it picks a pooled connection which the server is just closing, because it
/// restarts or its idle timeout is up. No timing is involved, since the client
/// cannot see the closure before its request is on the way.
final class ConnectionClosingServer: @unchecked Sendable {
    /// How far a request gets on a connection that is being closed.
    enum Reach: Sendable {
        /// Only the request's head is read, so a request too large for the socket
        /// buffers never arrives in full.
        case head
        /// The whole request is read: the server may have acted on it.
        case body
    }

    private struct State {
        var listener: Int32 = -1
        var connections: Set<Int32> = []
        var acceptedConnections = 0
        /// Connections numbered up to this one close under their next request.
        var closing: (through: Int, reach: Reach) = (0, .body)
        var sessionID: String?
        var received: [String] = []
        var closedUnderRequest = 0
        var unanswered = 0
        var pingsToGather = 0
        var isSilent = false
    }

    private let condition = NSCondition()
    private var state = State()
    let url: URL

    init() throws {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        guard listener >= 0 else { throw POSIXError(.EIO) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let isListening = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, length) == 0 && listen(listener, 16) == 0 && getsockname(listener, $0, &length) == 0
            }
        }
        guard isListening else { close(listener); throw POSIXError(.EADDRINUSE) }
        url = URL(string: "http://127.0.0.1:\(UInt16(bigEndian: address.sin_port))/mcp")!
        state.listener = listener
        Thread.detachNewThread { [self] in accept(on: listener) }
    }

    // MARK: - Script

    /// Closes every connection accepted so far when its next request arrives.
    func closeConnections(after reach: Reach) {
        withState { $0.closing = ($0.acceptedConnections, reach) }
    }

    /// Closes every connection, present and future, under its request.
    func closeEveryConnection() {
        withState { $0.closing = (.max, .body) }
    }

    /// What a restart looks like to a client: its session is unknown, and its
    /// idle connections are on their way out.
    func restart() {
        withState { $0.sessionID = nil }
        closeConnections(after: .body)
    }

    /// Answers no ping until `count` of them wait together, which leaves the
    /// client with as many idle connections.
    func gatherPings(_ count: Int) {
        withState { $0.pingsToGather = count }
    }

    /// Receives requests from now on, but answers none.
    func stopAnswering() {
        withState { $0.isSilent = true }
    }

    func stop() {
        withState {
            $0.pingsToGather = 0
            for descriptor in $0.connections { shutdown(descriptor, SHUT_RDWR) }
            if $0.listener >= 0 { stopListening(on: $0.listener) }
            $0.listener = -1
        }
    }

    /// A POST for `method`, to send without a proxy.
    func request(_ method: String) throws -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = try JSONRPCMessage.makeEncoder().encode(JSONRPCMessage.request(id: 1, method: method))
        return request
    }

    // MARK: - Record

    /// How often a request for `method` arrived in full, answered or not.
    func received(_ method: String) -> Int {
        withState { $0.received.count { $0 == method } }
    }

    /// How many connections were closed under a request.
    var closedUnderRequest: Int { withState { $0.closedUnderRequest } }

    /// How many open connections carry a request that ``stopAnswering()`` left
    /// without an answer.
    var unanswered: Int { withState { $0.unanswered } }

    /// How many connections are open.
    var openConnections: Int { withState { $0.connections.count } }

    // MARK: - Serving

    private func withState<Value>(_ body: (inout State) -> Value) -> Value {
        condition.lock()
        defer { condition.broadcast(); condition.unlock() }
        return body(&state)
    }

    private func accept(on listener: Int32) {
        defer { close(listener) }
        while withState({ $0.listener >= 0 }) {
            let descriptor = Darwin.accept(listener, nil, nil)
            guard descriptor >= 0 else { continue }
            var noSignal: Int32 = 1
            setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
            let number = withState {
                $0.connections.insert(descriptor)
                $0.acceptedConnections += 1
                return $0.acceptedConnections
            }
            Thread.detachNewThread { [self] in
                serve(descriptor, number: number)
                _ = withState { $0.connections.remove(descriptor) }
                close(descriptor)
            }
        }
    }

    private func serve(_ descriptor: Int32, number: Int) {
        var pending = Data()
        while let head = readHead(from: descriptor, pending: &pending) {
            let closing = withState { state -> Reach? in
                guard number <= state.closing.through else { return nil }
                state.closedUnderRequest += 1
                return state.closing.reach
            }
            if closing == .head {
                // Only the server's own direction ends here. Closing with unread
                // data would reset the connection, and once a write has failed,
                // URLSession's metrics record an end for the cut-off request too.
                shutdown(descriptor, SHUT_WR)
                waitUntilStopped()
                return
            }
            guard let body = readBody(head.contentLength, from: descriptor, pending: &pending) else { return }
            if head.method == "GET" {
                openStream(on: descriptor)
                continue
            }
            guard let message = try? JSONDecoder().decode(JSONRPCMessage.self, from: body) else { return }
            withState { $0.received.append(message.method ?? "response") }
            if closing == .body { return }
            if message.method == "subscriptions/listen" {
                openStream(on: descriptor)
                continue
            }
            guard withState({ $0.isSilent }) else {
                write(answer(to: message, sessionID: head.sessionID), to: descriptor)
                continue
            }
            withState { $0.unanswered += 1 }
            // Returns once the client closes the connection.
            _ = readHead(from: descriptor, pending: &pending)
            withState { $0.unanswered -= 1 }
            return
        }
    }

    /// Answers with a stream that stays open, and quiet, until the client leaves.
    private func openStream(on descriptor: Int32) {
        // It starts with a comment, like the real server's, because URLSession
        // reports a response only once its body has begun.
        let fields = "Content-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n"
        write(Data("HTTP/1.1 200 OK\r\n\(fields)\r\nc\r\n: attached\n\n\r\n".utf8), to: descriptor)
    }

    private func answer(to message: JSONRPCMessage, sessionID: String?) -> Data {
        guard let id = message.id else { return response(202) }
        switch message.method {
        case "server/discover":
            return response(200, .errorResponse(id: id, error: .methodNotFound("server/discover")))
        case "initialize":
            let newSession = UUID().uuidString
            withState { $0.sessionID = newSession }
            return response(200, .response(id: id, result: [
                "protocolVersion": "2025-06-18", "capabilities": ["tools": [:]],
                "serverInfo": ["name": "ConnectionClosingServer", "version": "1.0"]
            ]), sessionID: newSession)
        default:
            guard sessionID != nil, sessionID == withState({ $0.sessionID }) else { return response(404) }
            if message.method == "ping" { gatherPing() }
            return response(200, .response(id: id, result: ["content": [["type": "text", "text": "done"]]]))
        }
    }

    private func gatherPing() {
        condition.lock()
        defer { condition.unlock() }
        guard state.pingsToGather > 0 else { return }
        state.pingsToGather -= 1
        condition.broadcast()
        while state.pingsToGather > 0 { condition.wait() }
    }

    private func waitUntilStopped() {
        condition.lock()
        defer { condition.unlock() }
        while state.listener >= 0 { condition.wait() }
    }

    private func response(_ status: Int, _ message: JSONRPCMessage? = nil, sessionID: String? = nil) -> Data {
        let body = message.flatMap { try? JSONRPCMessage.makeEncoder().encode($0) } ?? Data()
        let session = sessionID.map { "Mcp-Session-Id: \($0)\r\n" } ?? ""
        let head = "HTTP/1.1 \(status) X\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\n"
        return Data((head + session + "\r\n").utf8) + body
    }

    // MARK: - Sockets

    private struct Head {
        let method: String
        let contentLength: Int
        let sessionID: String?
    }

    /// Reads one request head; `nil` once the client has closed the connection.
    private func readHead(from descriptor: Int32, pending: inout Data) -> Head? {
        let separator = Data("\r\n\r\n".utf8)
        while pending.range(of: separator) == nil {
            guard readMore(from: descriptor, into: &pending) else { return nil }
        }
        let end = pending.range(of: separator)!
        let lines = (String(bytes: pending[..<end.lowerBound], encoding: .utf8) ?? "").components(separatedBy: "\r\n")
        pending = Data(pending[end.upperBound...])
        func value(_ name: String) -> String? {
            lines.first { $0.lowercased().hasPrefix(name + ":") }?
                .dropFirst(name.count + 1).trimmingCharacters(in: .whitespaces)
        }
        return Head(
            method: String(lines[0].prefix { $0 != " " }),
            contentLength: value("content-length").flatMap(Int.init) ?? 0,
            sessionID: value("mcp-session-id")
        )
    }

    private func readBody(_ length: Int, from descriptor: Int32, pending: inout Data) -> Data? {
        while pending.count < length {
            guard readMore(from: descriptor, into: &pending) else { return nil }
        }
        defer { pending = Data(pending.dropFirst(length)) }
        return pending.prefix(length)
    }

    private func readMore(from descriptor: Int32, into data: inout Data) -> Bool {
        var buffer = [UInt8](repeating: 0, count: 64 << 10)
        let count = read(descriptor, &buffer, buffer.count)
        guard count > 0 else { return false }
        data.append(contentsOf: buffer[..<count])
        return true
    }

    private func write(_ data: Data, to descriptor: Int32) {
        var bytes = Array(data)[...]
        while !bytes.isEmpty {
            let count = bytes.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
            guard count > 0 else { return }
            bytes = bytes.dropFirst(count)
        }
    }
}
#endif
