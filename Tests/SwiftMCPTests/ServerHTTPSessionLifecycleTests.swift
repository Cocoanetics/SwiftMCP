//
//  ServerHTTPSessionLifecycleTests.swift
//  SwiftMCP
//
//  Server-side outbound HTTPS/HTTP session lifecycle tests for OAuth proxy
//  forwarding and opt-in TLS abort regressions on libcurl 8.11+.
//

#if Server
import Foundation
import HTTPTypes
import SwiftCross
import Testing
@testable import SwiftMCP

#if canImport(Glibc)
import Glibc
private let lifecycleStreamSocket = Int32(SOCK_STREAM.rawValue)
#elseif canImport(Musl)
import Musl
private let lifecycleStreamSocket = SOCK_STREAM
#elseif canImport(Android)
import Android
private let lifecycleStreamSocket = SOCK_STREAM
#elseif canImport(Bionic)
import Bionic
private let lifecycleStreamSocket = SOCK_STREAM
#else
import Darwin
private let lifecycleStreamSocket = SOCK_STREAM
#endif

@Suite("Server HTTP session lifecycle", .tags(.unit), .loopbackShared, .timeLimit(.minutes(1)))
struct ServerHTTPSessionLifecycleTests {
    /// Set `SWIFTMCP_TLS_TEST_URL` (e.g. a local keep-alive HTTPS server) to
    /// run the TLS abort regression tests. Skipped in CI so CI never depends on
    /// network access or external certificates.
    private static var tlsTestURL: URL? {
        ProcessInfo.processInfo.environment["SWIFTMCP_TLS_TEST_URL"].flatMap(URL.init(string:))
    }

    // MARK: - Opt-in HTTPS abort regression tests

    @Test("Forwarding OAuth requests over HTTPS does not abort", .enabled(if: Self.tlsTestURL != nil))
    func oauthForwardingOverHTTPSDoesNotAbort() async throws {
        let baseURL = try #require(Self.tlsTestURL)
        let proxy = HTTPSSETransport(server: Calculator(), port: 0)
        proxy.oauthConfiguration = OAuthConfiguration(
            issuer: baseURL,
            authorizationEndpoint: baseURL.appendingPathComponent("authorize"),
            tokenEndpoint: baseURL.appendingPathComponent("token"),
            tokenValidator: { _ in true }
        )

        for number in 0..<5 {
            let response = try await proxy.handleOAuthProxy(
                request: OAuthResourceServerTests.request(.get, "/userinfo", token: "user-\(number)")
            )
            #expect(response.status != .internalServerError)
        }
        let tokenResponse = try await proxy.handleOAuthProxy(
            request: OAuthModeTests.request(.post, "/oauth/token", body: "grant_type=authorization_code")
        )
        #expect(tokenResponse.status != .internalServerError)
        // Let any session cleanup run before the test process exits.
        try await Task.sleep(nanoseconds: 200_000_000)
    }

    @Test("Delivering webhooks over HTTPS does not abort", .enabled(if: Self.tlsTestURL != nil))
    func webhookDeliveryOverHTTPSDoesNotAbort() async throws {
        let url = try #require(Self.tlsTestURL)
        let transport = URLSessionWebhookTransport()
        for _ in 0..<5 {
            let response = try await transport.post(
                url: url, headers: ["Content-Type": "application/json"], body: Data("{}".utf8), timeout: 10
            )
            #expect(response.statusCode > 0)
            #expect(response.body == nil)
        }
        try await Task.sleep(nanoseconds: 200_000_000)
    }

    @Test("Verifying webhook callbacks over HTTPS does not abort", .enabled(if: Self.tlsTestURL != nil))
    func webhookVerificationOverHTTPSDoesNotAbort() async throws {
        let url = try #require(Self.tlsTestURL)
        let transport = URLSessionWebhookTransport()
        for _ in 0..<5 {
            let response = try await transport.post(
                url: url, headers: ["Content-Type": "application/json"],
                body: Data("{}".utf8), timeout: 10, maxResponseBytes: 4096
            )
            #expect(response.statusCode > 0)
            #expect(response.body != nil)
        }
        try await Task.sleep(nanoseconds: 200_000_000)
    }

    // MARK: - OAuth forwarding concurrency and connections

    @Test("Stalled OAuth forwarding requests do not block other forwarded requests to the issuer")
    func oauthForwardingStalledRequestsDoNotBlockOthers() async throws {
        let arrived = HTTPTransportBox(0)
        let release = AsyncStream<Void>.makeStream()
        let issuer = HTTPSSETransport(host: "127.0.0.1", port: 0)
        issuer.addRoute(.get, "/oauth/slow", handler: { _ in
            arrived.modify { $0 += 1 }
            for await _ in release.stream {}
            return HTTPRouteResponse<Data?>(status: .ok, body: Data("slow".utf8))
        })
        issuer.addRoute(.get, "/userinfo", handler: { _ in
            HTTPRouteResponse<Data?>(
                status: .ok, headerFields: [.contentType: "application/json"], body: Data(#"{"sub":"alice"}"#.utf8)
            )
        })
        try await issuer.start()
        let proxy = HTTPSSETransport(server: Calculator(), port: 0)
        let issuerURL = URL(string: "http://127.0.0.1:\(issuer.port)")!
        proxy.oauthConfiguration = OAuthConfiguration(
            issuer: issuerURL,
            authorizationEndpoint: issuerURL.appendingPathComponent("authorize"),
            tokenEndpoint: issuerURL.appendingPathComponent("token"),
            tokenValidator: { _ in true }
        )

        do {
            let slowTasks = (0..<8).map { _ in
                Task {
                    try await proxy.handleOAuthProxy(request: OAuthResourceServerTests.request(.get, "/oauth/slow"))
                }
            }
            #expect(await HTTPTransportTestHelpers.waitForCondition { arrived.value == 8 })

            let fast = try await proxy.handleOAuthProxy(
                request: OAuthResourceServerTests.request(.get, "/userinfo", token: "alice")
            )
            #expect(fast.status == .ok)
            #expect(fast.body.flatMap { String(bytes: $0, encoding: .utf8) } == #"{"sub":"alice"}"#)

            release.continuation.finish()
            for task in slowTasks {
                let response = try await task.value
                #expect(response.status == .ok)
            }
            try await issuer.stop()
        } catch {
            release.continuation.finish()
            try? await issuer.stop()
            throw error
        }
    }

    @Test("Forwarded OAuth POSTs each use a fresh connection to a keep-alive issuer")
    func oauthForwardingPostsUseFreshConnections() async throws {
        let server = try KeepAliveTestServer()
        defer { server.stop() }

        let proxy = HTTPSSETransport(server: Calculator(), port: 0)
        let issuerURL = URL(string: "http://127.0.0.1:\(server.port)")!
        proxy.oauthConfiguration = OAuthConfiguration(
            issuer: issuerURL,
            authorizationEndpoint: issuerURL.appendingPathComponent("authorize"),
            tokenEndpoint: issuerURL.appendingPathComponent("token"),
            tokenValidator: { _ in true }
        )

        let body1 = "grant_type=authorization_code&code=first"
        let first = try await proxy.handleOAuthProxy(
            request: OAuthModeTests.request(.post, "/oauth/token", body: body1)
        )
        #expect(first.status == .ok)
        #expect(first.body.flatMap { String(bytes: $0, encoding: .utf8) } == "conn=1:\(body1)")

        // The issuer would keep this connection open unless the client asks it to close.
        #expect(await HTTPTransportTestHelpers.waitForCondition { server.activeConnections == 0 })

        let body2 = "grant_type=authorization_code&code=second"
        let second = try await proxy.handleOAuthProxy(
            request: OAuthModeTests.request(.post, "/oauth/token", body: body2)
        )
        #expect(second.status == .ok)
        #expect(second.body.flatMap { String(bytes: $0, encoding: .utf8) } == "conn=2:\(body2)")
        #expect(server.acceptedConnections == 2)
    }
}

/// Minimal HTTP/1.1 server on 127.0.0.1 that keeps each connection open until the
/// client closes it or asks for that with `Connection: close`.
internal final class KeepAliveTestServer: @unchecked Sendable {
    let port: Int
    private let listenFD: Int32
    private let trickleHeaders: Bool
    private let lock = NSLock()
    private var accepted = 0
    private var active = 0
    private var stopped = false
    private var clientFDs: [Int32] = []

    var acceptedConnections: Int { lock.withLock { accepted } }
    var activeConnections: Int { lock.withLock { active } }

    init(trickleHeaders: Bool = false) throws {
        self.trickleHeaders = trickleHeaders
        let socketFD = socket(AF_INET, lifecycleStreamSocket, 0)
        guard socketFD >= 0 else { throw POSIXError(.EIO) }
        var yes: Int32 = 1
        setsockopt(socketFD, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(socketFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(socketFD, 64) == 0 else { close(socketFD); throw POSIXError(.EADDRINUSE) }
        var actual = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(socketFD, $0, &len) }
        }
        listenFD = socketFD
        port = Int(UInt16(bigEndian: actual.sin_port))
        Thread.detachNewThread { [self] in acceptLoop() }
    }

    func stop() {
        let fds: [Int32] = lock.withLock {
            stopped = true
            let current = clientFDs
            clientFDs = []
            return current
        }
        fds.forEach { shutdown($0, Int32(SHUT_RDWR)) }
        shutdown(listenFD, Int32(SHUT_RDWR))
        close(listenFD)
    }

    private func acceptLoop() {
        while true {
            let clientFD = accept(listenFD, nil, nil)
            guard clientFD >= 0 else { return }
            #if canImport(Darwin)
            // A client may leave in the middle of an answer. Without this the next write
            // ends the whole test process; on Linux SwiftMCP ignores the signal.
            var noSignal: Int32 = 1
            setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
            #endif
            let connectionNumber: Int? = lock.withLock {
                guard !stopped else { return nil }
                accepted += 1
                active += 1
                clientFDs.append(clientFD)
                return accepted
            }
            guard let connectionNumber else { close(clientFD); return }
            Thread.detachNewThread { [self] in serve(clientFD, connectionNumber: connectionNumber) }
        }
    }

    private func serve(_ clientFD: Int32, connectionNumber: Int) {
        defer {
            lock.withLock {
                active -= 1
                clientFDs.removeAll { $0 == clientFD }
            }
            close(clientFD)
        }
        while let (wantsClose, bodyText) = readRequest(from: clientFD) {
            if trickleHeaders {
                guard writeAll("HTTP/1.1 200 OK\r\n", to: clientFD) else { return }
                // Complete header lines keep arriving below the idle timeout, but
                // the response head takes three seconds to finish.
                for index in 0..<150 {
                    guard writeAll("X-Trickle-\(index): yes\r\n", to: clientFD) else { return }
                    usleep(20_000)
                }
            }
            let replyBody = "conn=\(connectionNumber):\(bodyText)"
            let connectionHeader = wantsClose ? "close" : "keep-alive"
            let response = """
                HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: \(replyBody.utf8.count)\r\n\
                Connection: \(connectionHeader)\r\n\r\n\(replyBody)
                """
            let answer = trickleHeaders ? "Content-Length: 0\r\n\r\n" : response
            guard writeAll(answer, to: clientFD), !wantsClose else { return }
        }
    }

    private func readRequest(from clientFD: Int32) -> (wantsClose: Bool, bodyText: String)? {
        var buffer = [UInt8](repeating: 0, count: 4096)
        let separator = Data("\r\n\r\n".utf8)
        var data = Data()
        while data.range(of: separator) == nil {
            let count = read(clientFD, &buffer, buffer.count)
            guard count > 0 else { return nil }
            data.append(contentsOf: buffer[0..<count])
        }
        guard let split = data.range(of: separator) else { return nil }
        let headers = parseHeaders(data[..<split.lowerBound])
        var body = Data(data[split.upperBound...])
        let expected = Int(headers["content-length"] ?? "") ?? 0
        while body.count < expected {
            let count = read(clientFD, &buffer, buffer.count)
            guard count > 0 else { return nil }
            body.append(contentsOf: buffer[0..<count])
        }
        let wantsClose = headers["connection"]?.lowercased().contains("close") == true
        let bodyText = String(bytes: body.prefix(expected), encoding: .utf8) ?? ""
        return (wantsClose, bodyText)
    }

    private func parseHeaders(_ headData: Data) -> [String: String] {
        let head = String(bytes: headData, encoding: .utf8) ?? ""
        var headers: [String: String] = [:]
        for line in head.components(separatedBy: "\r\n").dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[line[..<colon].lowercased()] = value
        }
        return headers
    }

    private func writeAll(_ text: String, to clientFD: Int32) -> Bool {
        let bytes = Array(text.utf8)
        var offset = 0
        while offset < bytes.count {
            let written = bytes[offset...].withUnsafeBytes { write(clientFD, $0.baseAddress, $0.count) }
            guard written > 0 else { return false }
            offset += written
        }
        return true
    }
}
#endif
