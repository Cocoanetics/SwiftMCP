#if Server
import Foundation
@testable import SwiftMCP

#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(Android)
import Android
#elseif canImport(Bionic)
import Bionic
#elseif os(Windows)
import WinSDK
#else
import Darwin
#endif

/// One request seen by ``LocalWebhookReceiver``.
struct ReceivedWebhook: Sendable {
    let method: String
    /// The path and query, as they were sent.
    let target: String
    let headers: [String: String]
    let body: Data
}

/// Where ``LoopbackTransport`` sends a webhook: a loopback port and the path that
/// identifies one receiver on it.
struct LoopbackTarget: Sendable {
    let port: Int
    let path: String

    /// For tests whose deliveries never reach the transport.
    static let unused = LoopbackTarget(port: 1, path: "/unused")
}

/// A loopback port that is held but never listened on, so every connection is
/// refused for as long as the endpoint lives. Unlike a stopped receiver's port,
/// a parallel test cannot bind it in the meantime.
final class RefusingEndpoint: @unchecked Sendable {
    private let lock = NSLock()
    private var socket: LoopbackSocket?
    let target: LoopbackTarget

    init() throws {
        let (socket, port) = try bindLoopbackSocket()
        self.socket = socket
        self.target = LoopbackTarget(port: port, path: "/refused")
    }

    func stop() {
        lock.lock()
        let held = socket
        socket = nil
        lock.unlock()
        if let held { closeSocket(held) }
    }
}

/// A loopback endpoint that never reacts to a connection attempt, like a host
/// behind a firewall that silently drops packets.
final class SilentEndpoint: @unchecked Sendable {
    private let lock = NSLock()
    private var sockets: [LoopbackSocket] = []
    let url: URL

    init() throws {
        #if canImport(Darwin)
        // Darwin routes all of 127/8 to the loopback interface, which only holds
        // 127.0.0.1, and drops what arrives there for any other address.
        url = URL(string: "http://127.91.17.5:8080")!
        #else
        let (listener, port) = try bindLoopbackSocket()
        url = URL(string: "http://127.0.0.1:\(port)")!
        sockets.append(listener)
        #if os(Windows)
        // Windows refuses attempts while a listener's queue is full, but leaves
        // them waiting when the listener wants to decide about each one itself.
        guard holdConnectionAttempts(of: listener) else { stop(); throw POSIXError(.EIO) }
        guard listen(listener, 1) == 0 else { stop(); throw POSIXError(.EIO) }
        #else
        // Linux drops connection attempts while a listener's queue is full. One
        // connection fills this one, and nobody accepts it.
        guard listen(listener, 0) == 0 else { stop(); throw POSIXError(.EIO) }
        let filler = try openStreamSocket()
        sockets.append(filler)
        guard connectToLoopback(filler, port: port) else { stop(); throw POSIXError(.EIO) }
        #endif
        #endif
    }

    func stop() {
        lock.lock()
        let held = sockets
        sockets = []
        lock.unlock()
        held.forEach { closeSocket($0) }
    }
}

/// A minimal HTTP/1.1 receiver on an ephemeral loopback port.
///
/// Each receiver only accepts requests for its own random path and answers
/// anything else with 421 Misdirected Request without recording it, so a POST
/// that reaches the wrong receiver fails the test instead of counting as a delivery.
/// It writes nothing to the log.
final class LocalWebhookReceiver: @unchecked Sendable {
    typealias Handler = @Sendable (Int, ReceivedWebhook) -> (status: Int, headers: [String: String])
    typealias BodyHandler = @Sendable (ReceivedWebhook) -> Data

    private let lock = NSLock()
    private var received: [ReceivedWebhook] = []
    private var listener: LoopbackSocket?
    private let handler: Handler
    private let responseBody: BodyHandler?
    private let acceptsSubpaths: Bool
    let port: Int
    let path = "/hook/\(UUID().uuidString)"

    var target: LoopbackTarget { LoopbackTarget(port: port, path: path) }
    var requests: [ReceivedWebhook] { lock.lock(); defer { lock.unlock() }; return received }

    /// - Parameters:
    ///   - acceptsSubpaths: Whether it also answers the paths below its own, as a server with
    ///     several endpoints does.
    ///   - responseBody: The body of each answer; empty when `nil`.
    init(acceptsSubpaths: Bool = false, responseBody: BodyHandler? = nil, handler: @escaping Handler) throws {
        self.handler = handler
        self.acceptsSubpaths = acceptsSubpaths
        self.responseBody = responseBody
        let (listener, port) = try bindLoopbackSocket()
        guard listen(listener, 16) == 0 else { closeSocket(listener); throw POSIXError(.EIO) }
        self.port = port
        self.listener = listener
        // A client may leave before its answer. The process does not always ignore the signal that
        // raises: the curl 8.9.1 in Swift's SDK for Android restores the default action.
        POSIXSignalShield.withSIGPIPEBlockedForNewThreads {
            Thread.detachNewThread { [self] in serve(listener) }
        }
    }

    func stop() {
        lock.withLock {
            guard let listener else { return }
            stopListening(on: listener)
            self.listener = nil
        }
    }

    private func serve(_ listener: LoopbackSocket) {
        defer { closeSocket(listener) }
        while lock.withLock({ self.listener != nil }) {
            guard let connection = acceptConnection(on: listener) else { continue }
            handle(connection)
            closeSocket(connection)
        }
    }

    private func handle(_ connection: LoopbackSocket) {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        let separator = Data("\r\n\r\n".utf8)
        while data.range(of: separator) == nil {
            let count = receiveBytes(from: connection, into: &buffer)
            if count <= 0 { return }
            data.append(contentsOf: buffer[0..<count])
        }
        let split = data.range(of: separator)!
        let head = String(bytes: data[..<split.lowerBound], encoding: .utf8) ?? ""
        let lines = head.components(separatedBy: "\r\n")
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[line[..<colon].lowercased()] = value
        }
        var body = Data(data[split.upperBound...])
        let expected = Int(headers["content-length"] ?? "") ?? 0
        while body.count < expected {
            let count = receiveBytes(from: connection, into: &buffer)
            if count <= 0 { break }
            body.append(contentsOf: buffer[0..<count])
        }

        // Checked only after the body is drained: closing with unread bytes would send
        // a TCP RST that can discard the 421 before the client reads it.
        let requestLine = (lines.first ?? "").split(separator: " ").map(String.init)
        guard requestLine.count > 1,
              requestLine[1] == path || acceptsSubpaths && requestLine[1].hasPrefix(path + "/") else {
            respond(on: connection, status: 421, headers: [:])
            return
        }

        let request = ReceivedWebhook(
            method: requestLine[0], target: requestLine[1], headers: headers, body: body)
        lock.lock()
        received.append(request)
        let number = received.count
        lock.unlock()

        let (status, extra) = handler(number, request)
        respond(on: connection, status: status, headers: extra, body: responseBody?(request) ?? Data())
    }

    private func respond(on connection: LoopbackSocket, status: Int, headers: [String: String], body: Data = Data()) {
        var response = "HTTP/1.1 \(status) X\r\nContent-Length: \(body.count)\r\nConnection: close\r\n"
        for (name, value) in headers { response += "\(name): \(value)\r\n" }
        response += "\r\n"
        sendBytes(Array(response.utf8) + Array(body), to: connection)
    }
}
#endif
