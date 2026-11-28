#if Client && canImport(Darwin)
import Foundation
@testable import SwiftMCP

/// A scripted Streamable HTTP responder behind a `URLProtocol`: it answers an
/// `events/stream` POST with an open SSE stream carrying `active`, an event for
/// another subscription and an event for this one, and records when the client
/// aborts the request. Each stub has its own host, so parallel tests never share
/// state.
final class HTTPEventStreamStub: @unchecked Sendable {
    let url: URL
    let session: MCPProxyHTTPSession
    private let lock = NSLock()
    private var requests: [JSONRPCMessage.JSONRPCRequestData] = []
    private var stopped: [JSONRPCID] = []

    init() {
        let host = "stub-\(UUID().uuidString.lowercased()).invalid"
        url = URL(string: "http://\(host)/mcp")!
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HTTPEventStreamStubProtocol.self]
        session = MCPProxyHTTPSession(configuration: configuration)
        HTTPEventStreamStubProtocol.register(self, host: host)
    }

    var streamRequests: [JSONRPCMessage.JSONRPCRequestData] {
        lock.withLock { requests }
    }

    var stoppedIDs: [JSONRPCID] {
        lock.withLock { stopped }
    }

    fileprivate func record(_ request: JSONRPCMessage.JSONRPCRequestData) {
        lock.withLock { requests.append(request) }
    }

    fileprivate func recordStop(_ id: JSONRPCID) {
        lock.withLock { stopped.append(id) }
    }

    /// The SSE frames sent for request `id` before the stream goes quiet.
    fileprivate static func frames(for id: JSONRPCID) throws -> Data {
        let otherID = JSONRPCID.string("someone-else")
        let messages = [
            MCPServerProxyEventStreamTests.notification(
                MCPEventsExtension.Notification.active,
                id,
                ["cursor": .string("c1"), "heartbeatMs": .integer(60_000)]
            ),
            MCPServerProxyEventStreamTests.notification(
                MCPEventsExtension.Notification.event,
                otherID,
                MCPServerProxyEventStreamTests.occurrence("foreign", cursor: "x")
            ),
            MCPServerProxyEventStreamTests.notification(
                MCPEventsExtension.Notification.event,
                id,
                MCPServerProxyEventStreamTests.occurrence("e1", cursor: "c2")
            )
        ]
        var data = Data()
        for message in messages {
            data.append(Data("data: ".utf8))
            data.append(try JSONRPCMessage.makeEncoder().encode(message))
            data.append(Data("\n\n".utf8))
        }
        return data
    }
}

final class HTTPEventStreamStubProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var stubs: [String: HTTPEventStreamStub] = [:]
    private var requestID: JSONRPCID?

    fileprivate static func register(_ stub: HTTPEventStreamStub, host: String) {
        lock.withLock { stubs[host] = stub }
    }

    private var stub: HTTPEventStreamStub? {
        guard let host = request.url?.host else { return nil }
        return Self.lock.withLock { Self.stubs[host] }
    }

    override static func canInit(with request: URLRequest) -> Bool { true }

    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let stub, let url = request.url,
              let body = Self.body(of: request),
              case .request(let rpcRequest)? = try? JSONDecoder().decode(JSONRPCMessage.self, from: body),
              rpcRequest.method == MCPEventsExtension.streamMethod,
              let frames = try? HTTPEventStreamStub.frames(for: rpcRequest.id) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        requestID = rpcRequest.id
        stub.record(rpcRequest)
        let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "text/event-stream"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: frames)
        // No final result: the stream stays open until the client aborts it.
    }

    override func stopLoading() {
        if let requestID {
            stub?.recordStop(requestID)
        }
    }

    private static func body(of request: URLRequest) -> Data? {
        if let body = request.httpBody {
            return body
        }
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
#endif
