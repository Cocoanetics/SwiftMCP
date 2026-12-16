//
//  UnixSocketTransportTests.swift
//  SwiftMCP
//
//  `UnixSocketTransport` and the client's `.unix` config over a real socket in a
//  temporary directory: tool calls, notifications, peer credentials, the socket
//  file's mode and its life cycle.
//

#if Server && Client && !os(Windows)
import Foundation
import Logging
import Testing
@testable import SwiftMCP
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(Android)
import Android
#endif

/// Reports what the server knows about the session that calls it.
@MCPServer(name: "UnixSocketTest", version: "1.0")
actor UnixSocketTestServer {
    /// Describes the peer credentials of the calling session.
    /// - Returns: The credentials, or `none`.
    @MCPTool(description: "Reports the caller's peer credentials")
    func whoAmI() async -> String {
        await Session.current?.peerCredentials?.description ?? "none"
    }

    /// Reports the access token the session initialized with (legacy era) and
    /// the one in this request's `_meta` (both eras).
    /// - Returns: `session=<token> meta=<token>`, `-` for a missing one.
    @MCPTool(description: "Reports the access tokens the server sees")
    func accessToken() async -> String {
        let session = await Session.current?.accessToken ?? "-"
        let meta = RequestContext.current?.meta?.accessToken ?? "-"
        return "session=\(session) meta=\(meta)"
    }

    /// Sends the caller a progress and a log notification before answering.
    /// - Parameter text: The notifications' text.
    /// - Returns: `sent`.
    @MCPTool(description: "Sends the caller notifications")
    func notify(text: String) async -> String {
        await RequestContext.current?.reportProgress(0.5, total: 1, message: text)
        await Session.current?.sendLogNotification(LogMessage(level: .warning, message: text))
        return "sent"
    }
}

private actor UnixNotificationCapture: MCPServerProxyLogNotificationHandling,
    MCPServerProxyProgressNotificationHandling {
    private(set) var logs: [String] = []
    private(set) var progress: [String] = []

    func mcpServerProxy(_ proxy: MCPServerProxy, didReceiveLog message: LogMessage) async {
        logs.append(message.data.stringValue ?? "\(message.data)")
    }

    func mcpServerProxy(_ proxy: MCPServerProxy, didReceiveProgress progress: ProgressNotification) async {
        self.progress.append(progress.message ?? "")
    }
}

/// A short temporary directory: `sun_path` leaves little room, and the system's
/// per-user temporary directory on macOS already takes half of it. Android has no
/// `/tmp`, so there the system's temporary directory (`$TMPDIR`) is used instead.
private struct SocketDirectory {
    let path: String

    init() throws {
        let base = access("/tmp", W_OK) == 0
            ? "/tmp"
            : FileManager.default.temporaryDirectory.path
        var template = Array((base + "/smcp.XXXXXX").utf8CString)
        guard let created = template.withUnsafeMutableBufferPointer({ mkdtemp($0.baseAddress!) }) else {
            throw UnixSocketError.operationFailed(operation: "mkdtemp()", path: base, errno: errno)
        }
        path = String(cString: created)
    }

    var socket: String { path + "/mcp.sock" }

    func remove() {
        try? FileManager.default.removeItem(atPath: path)
    }
}

private func fileInfo(_ path: String) -> stat? {
    var info = stat()
    return lstat(path, &info) == 0 ? info : nil
}

private func waitUntil(_ condition: @Sendable () async -> Bool) async -> Bool {
    for _ in 0..<200 {
        if await condition() { return true }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return await condition()
}

private func expectedPeer() -> String {
    PeerCredentials(uid: geteuid(), gid: getegid(), pid: getpid()).description
}

/// Whether this test process may create socket files. Android's SELinux policy
/// denies `bind()` on a filesystem socket to the emulator's test process (EACCES),
/// so the tests that need a live socket are skipped there; the ones that fail
/// before binding still run.
#if os(Android)
private let bindsSocketFiles = false
#else
private let bindsSocketFiles = true
#endif

private let needsSocketFiles: ConditionTrait = .enabled(
    if: bindsSocketFiles,
    "Android's SELinux policy denies bind() on socket files to the test process"
)

@Suite("Unix socket transport", .serialized, .timeLimit(.minutes(1)))
struct UnixSocketTransportTests {
    @Test("A tool call, a notification and the peer's uid travel over a real socket", needsSocketFiles)
    func roundTrip() async throws {
        let directory = try SocketDirectory()
        defer { directory.remove() }
        let transport = UnixSocketTransport(server: UnixSocketTestServer(), path: directory.socket)
        try await transport.start()

        let proxy = MCPServerProxy(config: .unix(config: MCPServerUnixConfig(path: directory.socket)))
        let notifications = UnixNotificationCapture()
        await proxy.setLogNotificationHandler(notifications)
        await proxy.setProgressNotificationHandler(notifications)
        await proxy.setMeta(["accessToken": "secret-token"])
        try await proxy.connect()

        let peer = try await proxy.callTool("whoAmI")
        #expect(peer == expectedPeer())
        #expect(peer.hasPrefix("uid=\(getuid()) "))

        // The proxy's base `_meta` rides on every request, as over TCP.
        let tokens = try await proxy.callTool("accessToken")
        #expect(tokens.hasSuffix(" meta=secret-token"))

        let sent = try await proxy.callTool("notify", arguments: ["text": "halfway"])
        #expect(sent == "sent")
        #expect(await waitUntil { await notifications.progress.contains("halfway") })

        // A broadcast reaches the session too.
        await transport.broadcastLog(LogMessage(level: .error, message: "to everyone"))
        #expect(await waitUntil { await notifications.logs.contains("to everyone") })

        let diagnostics = await transport.diagnostics()
        #expect(diagnostics.connections == 1)
        #expect(diagnostics.perSession?.first?.transport == "unix")
        #expect(diagnostics.perSession?.first?.peer == expectedPeer())

        await proxy.disconnect()
        #expect(await waitUntil { transport.connectionCount == 0 })
        try await transport.stop()
    }

    @Test("A legacy-era client initializes its session with its access token", needsSocketFiles)
    func legacyEra() async throws {
        let directory = try SocketDirectory()
        defer { directory.remove() }
        let transport = UnixSocketTransport(server: UnixSocketTestServer(), path: directory.socket)
        try await transport.start()

        let proxy = MCPServerProxy(config: .unix(config: MCPServerUnixConfig(path: directory.socket)))
        await proxy.setEraPreference(.legacy)
        let notifications = UnixNotificationCapture()
        await proxy.setLogNotificationHandler(notifications)
        await proxy.setMeta(["accessToken": "secret-token"])
        try await proxy.connect()

        // `initialize` carried the token, so the session holds it.
        #expect(try await proxy.callTool("accessToken") == "session=secret-token meta=secret-token")
        #expect(try await proxy.callTool("whoAmI") == expectedPeer())
        #expect(try await proxy.callTool("notify", arguments: ["text": "logged"]) == "sent")
        #expect(await waitUntil { await notifications.logs.contains("logged") })

        await proxy.disconnect()
        try await transport.stop()
    }

    @Test("A one-shot client that half-closes still gets every reply", needsSocketFiles)
    func halfCloseDrains() async throws {
        let directory = try SocketDirectory()
        defer { directory.remove() }
        let transport = UnixSocketTransport(server: UnixSocketTestServer(), path: directory.socket)
        try await transport.start()

        let lines = [
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","#
                + #""capabilities":{},"clientInfo":{"name":"raw","version":"1"}}}"#,
            #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"whoAmI","arguments":{}}}"#
        ]
        let path = directory.socket
        let replies = try await Task.detached { () -> String in
            let descriptor = try UnixSocket.connect(path: path)
            defer { _ = close(descriptor) }
            let request = Array((lines.joined(separator: "\n") + "\n").utf8)
            _ = request.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
            _ = shutdown(descriptor, Int32(SHUT_WR))
            var received: [UInt8] = []
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
                guard count > 0 else { break }
                received += buffer[0..<count]
            }
            return String(bytes: received, encoding: .utf8) ?? ""
        }.value

        let answered = replies.split(separator: "\n")
        #expect(answered.count == 2)
        #expect(answered.last?.contains(#""id":2"#) == true)
        #expect(answered.last?.contains("uid=\(getuid())") == true)
        #expect(await waitUntil { transport.connectionCount == 0 })
        try await transport.stop()
    }

    @Test("Sessions of other transports have no peer credentials")
    func otherTransportsHaveNone() async throws {
        let proxy = MCPServerProxy(config: .stdioHandles(server: UnixSocketTestServer()))
        try await proxy.connect()
        #expect(try await proxy.callTool("whoAmI") == "none")
        await proxy.disconnect()
    }

    @Test("The socket file is 0600 by default", needsSocketFiles)
    func defaultMode() async throws {
        let directory = try SocketDirectory()
        defer { directory.remove() }
        let transport = UnixSocketTransport(path: directory.socket)
        try await transport.start()

        let info = try #require(fileInfo(directory.socket))
        #expect((info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFSOCK))
        #expect((info.st_mode & 0o777) == 0o600)
        try await transport.stop()
    }

    @Test("Mode and group are configurable for a service group", needsSocketFiles)
    func modeAndGroup() async throws {
        let directory = try SocketDirectory()
        defer { directory.remove() }
        let transport = UnixSocketTransport(path: directory.socket, mode: 0o660, groupID: getegid())
        try await transport.start()

        let info = try #require(fileInfo(directory.socket))
        #expect((info.st_mode & 0o777) == 0o660)
        #expect(info.st_gid == getegid())
        try await transport.stop()
    }

    @Test("Stopping removes the socket file, and the transport can start again", needsSocketFiles)
    func stopUnlinks() async throws {
        let directory = try SocketDirectory()
        defer { directory.remove() }
        let transport = UnixSocketTransport(server: UnixSocketTestServer(), path: directory.socket)
        try await transport.start()
        #expect(fileInfo(directory.socket) != nil)
        try await transport.stop()
        #expect(fileInfo(directory.socket) == nil)
        try await transport.stop()  // idempotent

        try await transport.start()
        let proxy = MCPServerProxy(config: .unix(config: MCPServerUnixConfig(path: directory.socket)))
        try await proxy.connect()
        #expect(try await proxy.callTool("whoAmI") == expectedPeer())
        await proxy.disconnect()
        try await transport.stop()
        #expect(fileInfo(directory.socket) == nil)
    }

    @Test("A stale socket file nobody listens on is replaced", needsSocketFiles)
    func staleSocketIsRemoved() async throws {
        let directory = try SocketDirectory()
        defer { directory.remove() }
        // Bound and closed without listening: what a crashed server leaves behind.
        let stale = try UnixSocket.makeStreamSocket(path: directory.socket)
        let bound = try UnixSocket.withAddress(path: directory.socket) { bind(stale, $0, $1) }
        #expect(bound == 0)
        _ = close(stale)
        #expect(try UnixSocket.occupant(of: directory.socket) == .staleSocket)

        let transport = UnixSocketTransport(server: UnixSocketTestServer(), path: directory.socket)
        try await transport.start()
        let proxy = MCPServerProxy(config: .unix(config: MCPServerUnixConfig(path: directory.socket)))
        try await proxy.connect()
        #expect(try await proxy.callTool("whoAmI") == expectedPeer())
        await proxy.disconnect()
        try await transport.stop()
    }

    @Test("A second server refuses a path another one listens on, and leaves it alone", needsSocketFiles)
    func refusesPathInUse() async throws {
        let directory = try SocketDirectory()
        defer { directory.remove() }
        let first = UnixSocketTransport(server: UnixSocketTestServer(), path: directory.socket)
        try await first.start()

        let second = UnixSocketTransport(server: UnixSocketTestServer(), path: directory.socket)
        await #expect(throws: UnixSocketError.addressInUse(path: directory.socket)) {
            try await second.start()
        }
        try await second.stop()

        // The first server still serves on its socket.
        let proxy = MCPServerProxy(config: .unix(config: MCPServerUnixConfig(path: directory.socket)))
        try await proxy.connect()
        #expect(try await proxy.callTool("whoAmI") == expectedPeer())
        await proxy.disconnect()
        try await first.stop()
    }

    @Test("A file that is not a socket is neither used nor removed")
    func refusesNonSocket() async throws {
        let directory = try SocketDirectory()
        defer { directory.remove() }
        #expect(FileManager.default.createFile(atPath: directory.socket, contents: Data("keep".utf8)))

        let transport = UnixSocketTransport(path: directory.socket)
        await #expect(throws: UnixSocketError.notASocket(path: directory.socket)) {
            try await transport.start()
        }
        #expect(FileManager.default.contents(atPath: directory.socket) == Data("keep".utf8))
    }

    @Test("A path longer than sun_path allows fails clearly, on both ends")
    func pathTooLong() async throws {
        let limit = UnixSocket.maximumPathLength
        #if canImport(Darwin)
        #expect(limit == 103)
        #elseif os(Linux)
        #expect(limit == 107)
        #endif
        let path = "/tmp/" + String(repeating: "s", count: limit - 4)
        #expect(path.utf8.count == limit + 1)
        let expected = UnixSocketError.pathTooLong(path: path, length: limit + 1, limit: limit)

        let transport = UnixSocketTransport(path: path)
        await #expect(throws: expected) {
            try await transport.start()
        }
        #expect(expected.errorDescription?.contains("at most \(limit) bytes") == true)

        let proxy = MCPServerProxy(config: .unix(config: MCPServerUnixConfig(path: path)))
        await #expect(throws: expected) {
            try await proxy.connect()
        }
    }

    @Test("Connecting where no server listens fails with the reason")
    func connectWithoutServer() async throws {
        let directory = try SocketDirectory()
        defer { directory.remove() }
        let proxy = MCPServerProxy(config: .unix(config: MCPServerUnixConfig(path: directory.socket)))
        await #expect(throws: UnixSocketError.connectionFailed(path: directory.socket, errno: ENOENT)) {
            try await proxy.connect()
        }
    }

    @Test("serve(over:) runs a decoupled transport and removes its socket when cancelled", needsSocketFiles)
    func decoupledServe() async throws {
        let directory = try SocketDirectory()
        defer { directory.remove() }
        let transport = UnixSocketTransport(path: directory.socket)
        let server = UnixSocketTestServer()
        let serving = Task {
            try await server.serve(
                over: [transport], gracefulShutdownSignals: [], logger: Logger(label: "test.unix")
            )
        }

        #expect(await waitUntil { (try? UnixSocket.occupant(of: directory.socket)) == .listeningSocket })
        let proxy = MCPServerProxy(config: .unix(config: MCPServerUnixConfig(path: directory.socket)))
        try await proxy.connect()
        #expect(try await proxy.callTool("whoAmI") == expectedPeer())

        serving.cancel()
        _ = await serving.result
        #expect(fileInfo(directory.socket) == nil)
        await proxy.disconnect()
    }
}
#endif
