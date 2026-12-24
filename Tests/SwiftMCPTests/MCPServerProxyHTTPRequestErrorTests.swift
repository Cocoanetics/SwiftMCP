#if Client && canImport(Darwin)
import Foundation
import Testing
@testable import SwiftMCP

@Suite("MCPServerProxy HTTP request errors")
struct MCPServerProxyHTTPRequestErrorTests {
    private func proxy(path: String) async -> MCPServerProxy {
        let url = URL(string: "http://request-errors.invalid/mcp/\(path)")!
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RequestFailureProtocol.self]
        let proxy = MCPServerProxy(config: .sse(config: MCPServerSseConfig(url: url)))
        await proxy.setRequestFailureSession(MCPProxyHTTPSession(configuration: configuration))
        return proxy
    }

    @Test("Request transport failures preserve their URLError code", arguments: [
        URLError.Code.cannotConnectToHost, .timedOut, .notConnectedToInternet, .networkConnectionLost
    ])
    func preservesTransportError(code: URLError.Code) async throws {
        let proxy = await proxy(path: String(code.rawValue))
        await #expect {
            try await proxy.ping()
        } throws: { ($0 as? URLError)?.code == code }
        await proxy.disconnect()
    }

    @Test("Malformed JSON responses preserve DecodingError")
    func preservesDecodingError() async throws {
        let proxy = await proxy(path: "json")
        await #expect(throws: DecodingError.self) {
            try await proxy.ping()
        }
        await proxy.disconnect()
    }

    @Test("Request transport cancellation becomes CancellationError")
    func normalizesTransportCancellation() async throws {
        let proxy = await proxy(path: String(URLError.Code.cancelled.rawValue))
        await #expect(throws: CancellationError.self) {
            try await proxy.ping()
        }
        await proxy.disconnect()
    }
}

/// Supplies failures before response headers, or an invalid JSON body, without
/// making a network request or relying on a timeout.
private final class RequestFailureProtocol: URLProtocol, @unchecked Sendable {
    override static func canInit(with request: URLRequest) -> Bool { true }

    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        if let code = Int(url.lastPathComponent) {
            client?.urlProtocol(self, didFailWithError: URLError(URLError.Code(rawValue: code)))
            return
        }
        let response = HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{invalid-json".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private extension MCPServerProxy {
    func setRequestFailureSession(_ session: MCPProxyHTTPSession) {
        httpSession = session
    }
}
#endif
