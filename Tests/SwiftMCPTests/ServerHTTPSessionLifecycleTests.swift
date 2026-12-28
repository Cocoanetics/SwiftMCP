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
/// client closes it or asks for that with `Connection: close`, which it can ignore.
internal final class KeepAliveTestServer: @unchecked Sendable {
    let port: Int
    private let listener: LoopbackSocket
    private let trickleHeaders: Bool
    private let neverAnswers: Bool
    private let ignoresClose: Bool
    private let lock = NSLock()
    private var accepted = 0
    private var receivedRequests = 0
    private var active = 0
    private var stopped = false
    private var clients: [LoopbackSocket] = []

    var acceptedConnections: Int { lock.withLock { accepted } }
    var requestCount: Int { lock.withLock { receivedRequests } }
    var activeConnections: Int { lock.withLock { active } }

    init(trickleHeaders: Bool = false, neverAnswers: Bool = false, ignoresClose: Bool = false) throws {
        self.trickleHeaders = trickleHeaders
        self.neverAnswers = neverAnswers
        self.ignoresClose = ignoresClose
        (listener, port) = try bindLoopbackSocket()
        guard listen(listener, 64) == 0 else { closeSocket(listener); throw POSIXError(.EIO) }
        // The threads that it starts inherit the block.
        POSIXSignalShield.withSIGPIPEBlockedForNewThreads {
            Thread.detachNewThread { [self] in acceptLoop() }
        }
    }

    func stop() {
        lock.withLock {
            guard !stopped else { return }
            stopped = true
            // Under the lock, because a connection's thread takes it off the list before closing it.
            clients.forEach { shutDownSocket($0) }
            stopListening(on: listener)
        }
    }

    private func acceptLoop() {
        defer { closeSocket(listener) }
        while !lock.withLock({ stopped }) {
            guard let client = acceptConnection(on: listener) else { continue }
            #if canImport(Darwin)
            // A client may leave in the middle of an answer. Without this the next write
            // ends the whole test process; on Linux and Android the thread blocks the signal.
            var noSignal: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
            #endif
            let connectionNumber: Int? = lock.withLock {
                guard !stopped else { return nil }
                accepted += 1
                active += 1
                clients.append(client)
                return accepted
            }
            guard let connectionNumber else { closeSocket(client); return }
            Thread.detachNewThread { [self] in serve(client, connectionNumber: connectionNumber) }
        }
    }

    private func serve(_ client: LoopbackSocket, connectionNumber: Int) {
        defer {
            lock.withLock {
                active -= 1
                clients.removeAll { $0 == client }
            }
            closeSocket(client)
        }
        var pending = Data()
        while let (wantsClose, bodyText) = readRequest(from: client, pending: &pending) {
            lock.withLock { receivedRequests += 1 }
            if neverAnswers { continue } // Waits until the client leaves.
            if trickleHeaders {
                guard sendBytes(Array("HTTP/1.1 200 OK\r\n".utf8), to: client) else { return }
                // Complete header lines keep arriving below the idle timeout, and the head
                // never ends: only the client's own limit can end the request.
                while sendBytes(Array("X-Trickle: yes\r\n".utf8), to: client) {
                    Thread.sleep(forTimeInterval: 0.02)
                }
                return
            }
            let replyBody = "conn=\(connectionNumber):\(bodyText)"
            let connectionHeader = wantsClose ? "close" : "keep-alive"
            let response = """
                HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: \(replyBody.utf8.count)\r\n\
                Connection: \(connectionHeader)\r\n\r\n\(replyBody)
                """
            guard sendBytes(Array(response.utf8), to: client), !wantsClose else { return }
        }
    }

    private func readRequest(
        from client: LoopbackSocket, pending data: inout Data
    ) -> (wantsClose: Bool, bodyText: String)? {
        var buffer = [UInt8](repeating: 0, count: 4096)
        let separator = Data("\r\n\r\n".utf8)
        while data.range(of: separator) == nil {
            let count = receiveBytes(from: client, into: &buffer)
            guard count > 0 else { return nil }
            data.append(contentsOf: buffer[0..<count])
        }
        guard let split = data.range(of: separator) else { return nil }
        let headers = parseHeaders(data[..<split.lowerBound])
        var body = Data(data[split.upperBound...])
        let expected = Int(headers["content-length"] ?? "") ?? 0
        while body.count < expected {
            let count = receiveBytes(from: client, into: &buffer)
            guard count > 0 else { return nil }
            body.append(contentsOf: buffer[0..<count])
        }
        let wantsClose = !ignoresClose && headers["connection"]?.lowercased().contains("close") == true
        let bodyText = String(bytes: body.prefix(expected), encoding: .utf8) ?? ""
        data = Data(body.dropFirst(expected))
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
}
#endif
