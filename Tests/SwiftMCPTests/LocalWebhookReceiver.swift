#if Server
import Foundation
@testable import SwiftMCP

#if canImport(Glibc)
import Glibc
private let streamSocket = Int32(SOCK_STREAM.rawValue)
#elseif canImport(Musl)
import Musl
private let streamSocket = SOCK_STREAM
#elseif canImport(Android)
import Android
private let streamSocket = SOCK_STREAM
#elseif canImport(Bionic)
import Bionic
private let streamSocket = SOCK_STREAM
#else
import Darwin
private let streamSocket = SOCK_STREAM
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

/// Binds a TCP socket to an ephemeral port on 127.0.0.1, without `SO_REUSEADDR`,
/// so the kernel never hands out a port another socket still holds.
func bindLoopbackSocket() throws -> (descriptor: Int32, port: Int) {
    let socketFD = socket(AF_INET, streamSocket, 0)
    guard socketFD >= 0 else { throw POSIXError(.EIO) }
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    address.sin_port = 0
    let bound = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(socketFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard bound == 0 else { close(socketFD); throw POSIXError(.EADDRINUSE) }
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(socketFD, $0, &length) }
    }
    return (socketFD, Int(UInt16(bigEndian: address.sin_port)))
}

/// Closes the port of a listener whose connections another thread accepts.
///
/// The descriptor's number stays taken until that thread closes it. If it became free here, the
/// next server could get it, and the thread, on its way back to `accept`, would take that server's clients.
func stopListening(on listener: Int32) {
    shutdown(listener, Int32(SHUT_RDWR)) // Ends a waiting `accept` on Linux.
    let placeholder = socket(AF_INET, streamSocket, 0)
    dup2(placeholder, listener) // And on Apple platforms.
    close(placeholder)
}

/// A loopback port that is held but never listened on, so every connection is
/// refused for as long as the endpoint lives. Unlike a stopped receiver's port,
/// a parallel test cannot bind it in the meantime.
final class RefusingEndpoint: @unchecked Sendable {
    private let lock = NSLock()
    private var descriptor: Int32
    let target: LoopbackTarget

    init() throws {
        let (descriptor, port) = try bindLoopbackSocket()
        self.descriptor = descriptor
        self.target = LoopbackTarget(port: port, path: "/refused")
    }

    func stop() {
        lock.lock()
        let held = descriptor
        descriptor = -1
        lock.unlock()
        if held >= 0 { close(held) }
    }
}

/// A loopback endpoint that never reacts to a connection attempt, like a host
/// behind a firewall that silently drops packets.
final class SilentEndpoint: @unchecked Sendable {
    private let lock = NSLock()
    private var descriptors: [Int32] = []
    let url: URL

    init() throws {
        #if canImport(Darwin)
        // Darwin routes all of 127/8 to the loopback interface, which only holds
        // 127.0.0.1, and drops what arrives there for any other address.
        url = URL(string: "http://127.91.17.5:8080")!
        #else
        // Linux drops connection attempts while a listener's queue is full. One
        // connection fills this one, and nobody accepts it.
        let (listener, port) = try bindLoopbackSocket()
        url = URL(string: "http://127.0.0.1:\(port)")!
        descriptors.append(listener)
        guard listen(listener, 0) == 0 else { stop(); throw POSIXError(.EADDRINUSE) }
        let filler = socket(AF_INET, streamSocket, 0)
        guard filler >= 0 else { stop(); throw POSIXError(.EIO) }
        descriptors.append(filler)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = UInt16(port).bigEndian
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(filler, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { stop(); throw POSIXError(.ECONNREFUSED) }
        #endif
    }

    func stop() {
        lock.lock()
        let held = descriptors
        descriptors = []
        lock.unlock()
        held.forEach { close($0) }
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
    private var descriptor: Int32 = -1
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
        let (socketFD, port) = try bindLoopbackSocket()
        guard listen(socketFD, 16) == 0 else { close(socketFD); throw POSIXError(.EADDRINUSE) }
        self.port = port
        self.descriptor = socketFD
        // A client may leave before its answer. The process does not always ignore the signal that
        // raises: the curl 8.9.1 in Swift's SDK for Android restores the default action.
        POSIXSignalShield.withSIGPIPEBlockedForNewThreads {
            Thread.detachNewThread { [self] in serve(socketFD) }
        }
    }

    func stop() {
        lock.withLock {
            guard descriptor >= 0 else { return }
            stopListening(on: descriptor)
            descriptor = -1
        }
    }

    private func serve(_ listener: Int32) {
        defer { close(listener) }
        while lock.withLock({ descriptor >= 0 }) {
            let connection = accept(listener, nil, nil)
            guard connection >= 0 else { continue }
            handle(connection)
            close(connection)
        }
    }

    private func handle(_ connection: Int32) {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        let separator = Data("\r\n\r\n".utf8)
        while data.range(of: separator) == nil {
            let count = read(connection, &buffer, buffer.count)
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
            let count = read(connection, &buffer, buffer.count)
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

    private func respond(on connection: Int32, status: Int, headers: [String: String], body: Data = Data()) {
        var response = "HTTP/1.1 \(status) X\r\nContent-Length: \(body.count)\r\nConnection: close\r\n"
        for (name, value) in headers { response += "\(name): \(value)\r\n" }
        response += "\r\n"
        let bytes = Array(response.utf8) + Array(body)
        var offset = 0
        while offset < bytes.count {
            let count = bytes[offset...].withUnsafeBytes { write(connection, $0.baseAddress, $0.count) }
            if count <= 0 { break }
            offset += count
        }
    }
}
#endif
