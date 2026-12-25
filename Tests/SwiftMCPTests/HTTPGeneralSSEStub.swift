#if Client && canImport(Darwin)
import Foundation
@testable import SwiftMCP

/// Answers POSTs immediately but delays the standalone notification GET. A
/// broadcast made before that GET attaches is dropped, matching server routing.
final class HTTPGeneralSSEStub: @unchecked Sendable {
    enum GETOutcome: Sendable {
        case stream
        case status(Int)
        case transportError
    }

    let url: URL
    let session: MCPProxyHTTPSession
    private let outcome: GETOutcome
    private let delay: TimeInterval
    private let holdGET: Bool
    private let lock = NSLock()
    private var order: [String] = []
    private var generalStream: HTTPGeneralSSEStubProtocol?
    private var heldGeneralStream: HTTPGeneralSSEStubProtocol?
    private var broadcastAttempts = 0
    private var sessionInvalidated = false
    private var nextSubscriptionBroadcast: URL?
    private var heldRejections: [HTTPGeneralSSEStubProtocol] = []
    private var holdsRejections = false
    private var invalidatesNextSubscription = false

    func invalidateOnNextSubscription() {
        lock.withLock {
            invalidatesNextSubscription = true
            order.removeAll()
        }
    }

    var pendingRejections: Int { lock.withLock { heldRejections.count } }

    func invalidateSession(holdPOSTs: Bool = false, closeStream: Bool = true) {
        let stream = lock.withLock {
            sessionInvalidated = true
            holdsRejections = holdPOSTs
            return generalStream
        }
        if closeStream { stream?.finish() }
    }

    func releaseRejections() {
        let streams = lock.withLock {
            let streams = heldRejections
            heldRejections = []
            holdsRejections = false
            return streams
        }
        for stream in streams {
            stream.respond(status: 404, contentType: "text/plain")
            stream.finish()
        }
    }

    init(outcome: GETOutcome = .stream, delay: TimeInterval = 1, holdGET: Bool = false) {
        self.outcome = outcome
        self.delay = delay
        self.holdGET = holdGET
        let host = "general-sse-\(UUID().uuidString.lowercased()).invalid"
        url = URL(string: "http://\(host)/mcp")!
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HTTPGeneralSSEStubProtocol.self]
        session = MCPProxyHTTPSession(configuration: configuration)
        HTTPGeneralSSEStubProtocol.register(self, host: host)
    }

    var requestOrder: [String] { lock.withLock { order } }
    var getAnswered: Bool { requestOrder.contains("GET answered") }
    var getStarted: Bool { requestOrder.contains("GET") }
    var broadcastCount: Int { lock.withLock { broadcastAttempts } }

    /// Simulates a server restart, including losing the old session's stream.
    /// The next successful subscription emits exactly one update immediately.
    func invalidateSessionAndBroadcastOnNextSubscription(uri: URL) {
        let stream = lock.withLock {
            sessionInvalidated = true
            nextSubscriptionBroadcast = uri
            let stream = generalStream
            generalStream = nil
            order.removeAll()
            return stream
        }
        stream?.finish()
    }

    func unregister() {
        HTTPGeneralSSEStubProtocol.unregister(host: url.host!)
        lock.withLock {
            generalStream = nil
            heldGeneralStream = nil
        }
    }

    /// Allows a cancellation test to keep headers pending until it has observed
    /// the result, independently of how quickly the test runner is scheduled.
    func releaseGeneralGET() {
        let stream = lock.withLock {
            let stream = heldGeneralStream
            heldGeneralStream = nil
            return stream
        }
        if let stream { answerGeneralGET(on: stream) }
    }

    func broadcastResourceUpdated(uri: URL) throws {
        let stream = lock.withLock {
            broadcastAttempts += 1
            order.append("broadcast")
            return generalStream
        }
        let notification = JSONRPCMessage.notification(
            method: "notifications/resources/updated",
            params: .object(["uri": .string(uri.absoluteString)])
        )
        let data = try JSONRPCMessage.makeEncoder().encode(notification)
        stream?.send(Data("data: ".utf8) + data + Data("\n\n".utf8))
    }

    fileprivate func respond(to stream: HTTPGeneralSSEStubProtocol) throws {
        if stream.request.httpMethod == "GET" {
            if lock.withLock({ sessionInvalidated }) {
                stream.respond(status: 404, contentType: "text/plain")
                stream.finish()
                return
            }
            lock.withLock {
                order.append("GET")
                if holdGET { heldGeneralStream = stream }
            }
            if !holdGET {
                DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [self] in
                    answerGeneralGET(on: stream)
                }
            }
            return
        }

        try respondToPOST(on: stream)
    }

    private func answerGeneralGET(on stream: HTTPGeneralSSEStubProtocol) {
        guard !stream.stopped else { return }
        lock.withLock { order.append("GET answered") }
        switch outcome {
        case .stream:
            lock.withLock { generalStream = stream }
            stream.respond(status: 200, contentType: "text/event-stream")
            stream.send(Data(": attached\n\n".utf8))
        case .status(let status):
            stream.respond(status: status, contentType: "text/plain")
            stream.finish()
        case .transportError:
            stream.fail(URLError(.cannotConnectToHost))
        }
    }

    private func holdRejection(_ stream: HTTPGeneralSSEStubProtocol) -> Bool {
        lock.withLock {
            if holdsRejections { heldRejections.append(stream) }
            return holdsRejections
        }
    }

    private func rejectsSession(for method: String) -> Bool {
        lock.withLock {
            if method == "initialize" {
                sessionInvalidated = false
            } else if method == "resources/subscribe", invalidatesNextSubscription {
                invalidatesNextSubscription = false
                sessionInvalidated = true
            }
            return sessionInvalidated
        }
    }

    private func respondToPOST(on stream: HTTPGeneralSSEStubProtocol) throws {
        guard let body = Self.body(of: stream.request) else {
            throw URLError(.badServerResponse)
        }
        let message = try JSONDecoder().decode(JSONRPCMessage.self, from: body)
        guard case .request(let request) = message else {
            stream.respond(status: 202, contentType: "application/json")
            stream.finish()
            return
        }
        lock.withLock { order.append(request.method) }
        if rejectsSession(for: request.method) {
            if holdRejection(stream) { return }
            stream.respond(status: 404, contentType: "text/plain")
            stream.finish()
            return
        }
        let result: JSONDictionary
        switch request.method {
        case "initialize":
            result = [
                "protocolVersion": .string(MCPProtocolVersion.latest),
                "capabilities": .object(["resources": .object(["subscribe": .bool(true)])]),
                "serverInfo": .object(["name": .string("DelayedGeneralSSE"), "version": .string("1")])
            ]
        case "resources/read":
            result = ["contents": .array([.object([
                "uri": request.params?["uri"] ?? .string("test://resource"),
                "mimeType": .string("text/plain"), "text": .string("initial")
            ])])]
        default:
            result = [:]
        }
        let subscriptionBroadcast = lock.withLock {
            guard request.method == "resources/subscribe" else { return nil as URL? }
            let uri = nextSubscriptionBroadcast
            nextSubscriptionBroadcast = nil
            return uri
        }
        let response = JSONRPCMessage.response(id: request.id, result: .object(result))
        stream.respond(status: 200, contentType: "application/json")
        stream.send(try JSONRPCMessage.makeEncoder().encode(response))
        stream.finish()
        if let subscriptionBroadcast { try broadcastResourceUpdated(uri: subscriptionBroadcast) }
    }

    private static func body(of request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

final class HTTPGeneralSSEStubProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var stubs: [String: HTTPGeneralSSEStub] = [:]
    private let stateLock = NSLock()
    private var isStopped = false

    var stopped: Bool { stateLock.withLock { isStopped } }

    fileprivate static func register(_ stub: HTTPGeneralSSEStub, host: String) {
        lock.withLock { stubs[host] = stub }
    }

    fileprivate static func unregister(host: String) {
        lock.withLock { stubs[host] = nil }
    }

    override static func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host else { return false }
        return lock.withLock { stubs[host] != nil }
    }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let host = request.url?.host,
              let stub = Self.lock.withLock({ Self.stubs[host] }) else {
            fail(URLError(.badServerResponse))
            return
        }
        do {
            try stub.respond(to: self)
        } catch {
            fail(error)
        }
    }

    override func stopLoading() {
        stateLock.withLock { isStopped = true }
    }

    fileprivate func respond(status: Int, contentType: String) {
        guard !stopped else { return }
        let response = HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": contentType, "Mcp-Session-Id": "delayed-general-session"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    }

    fileprivate func send(_ data: Data) {
        guard !stopped else { return }
        client?.urlProtocol(self, didLoad: data)
    }

    fileprivate func finish() {
        guard !stopped else { return }
        client?.urlProtocolDidFinishLoading(self)
    }

    fileprivate func fail(_ error: Error) {
        guard !stopped else { return }
        client?.urlProtocol(self, didFailWithError: error)
    }
}
#endif
