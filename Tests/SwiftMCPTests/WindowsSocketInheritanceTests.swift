//
//  WindowsSocketInheritanceTests.swift
//  SwiftMCP
//
//  Regression tests for #491: a process started while the HTTP server ran
//  inherited its sockets, so the port kept accepting after `stop()`.
//

#if Server && os(Windows)
import Foundation
import NIOCore
import NIOPosix
import Testing
import WinSDK
@testable import SwiftMCP

@Suite("Windows socket inheritance", .serialized, .loopbackExclusive, .timeLimit(.minutes(1)))
struct WindowsSocketInheritanceTests {

    /// The rule behind the fix, without swift-nio.
    @Test("A child process keeps an inheritable listener open, and not one whose inheritance is off")
    func childKeepsInheritableListener() throws {
        let inheritable = try bindLoopbackSocket()
        let kept = try bindLoopbackSocket()
        var open = [inheritable.socket, kept.socket]
        defer { open.forEach { closeSocket($0) } }
        #expect(SetHandleInformation(HANDLE(bitPattern: UInt(kept.socket)), DWORD(HANDLE_FLAG_INHERIT), 0))
        for socket in open {
            try #require(listen(socket, 8) == 0)
        }

        let child = try WaitingChild()
        defer { child.stop() }
        open.forEach { closeSocket($0) }
        open = []

        #expect(child.isRunning)
        #expect(try connects(to: inheritable.port), "The child holds this listener")
        #expect(try !connects(to: kept.port))
    }

    /// Clearing the flag once swift-nio has the socket would be too late for this child.
    @Test("A child process that starts right after the listener's socket is opened does not hold the port")
    func childStartedBeforeBindDoesNotHoldPort() async throws {
        let address = try SocketAddress(ipAddress: "127.0.0.1", port: 0)
        let listener = try NIOHTTPServerAdapter.makePrivateSocket(for: address)
        let child: WaitingChild
        do {
            child = try WaitingChild()
        } catch {
            closeSocket(listener)
            throw error
        }
        defer { child.stop() }
        try NIOHTTPServerAdapter.startListening(on: listener, at: address)

        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        do {
            let channel = try await ServerBootstrap(group: group).withBoundSocket(listener).get()
            let port = try #require(channel.localAddress?.port)
            #expect(try connects(to: port), "The listener works")
            try await channel.close()
            #expect(child.isRunning)
            #expect(try !connects(to: port))
        } catch {
            try? await group.shutdownGracefully()
            throw error
        }
        try await group.shutdownGracefully()
    }

    @Test("stop() closes the port and the connections although a child process is running")
    func stopClosesSocketsDespiteChild() async throws {
        let transport = HTTPSSETransport(server: Calculator(), host: "127.0.0.1", port: 0)
        try await transport.start()
        let port = transport.port
        let client = try openStreamSocket()
        defer { closeSocket(client) }
        let child: WaitingChild
        do {
            try #require(connectToLoopback(client, port: port))
            // The child can only inherit the connection once the server has accepted it.
            let accepted = await HTTPTransportTestHelpers.waitForCondition { transport.adapterConnectionCount == 1 }
            try #require(accepted)
            child = try WaitingChild()
        } catch {
            try? await transport.stop()
            throw error
        }
        defer { child.stop() }
        try await transport.stop()

        #expect(child.isRunning)
        #expect(try !connects(to: port))
        #expect(endsWithinFiveSeconds(client), "The client sees the end of its connection")
    }

    private func connects(to port: Int) throws -> Bool {
        let socket = try openStreamSocket()
        defer { closeSocket(socket) }
        return connectToLoopback(socket, port: port)
    }

    /// Whether the peer closes or resets the connection, instead of leaving the read to time out.
    private func endsWithinFiveSeconds(_ socket: LoopbackSocket) -> Bool {
        let limit = withUnsafeBytes(of: DWORD(5000)) {
            setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO,
                       $0.baseAddress?.assumingMemoryBound(to: CChar.self), Int32($0.count))
        }
        guard limit == 0 else { return false }
        var byte: CChar = 0
        let count = recv(socket, &byte, 1, 0)
        return count == 0 || (count < 0 && WSAGetLastError() != WSAETIMEDOUT)
    }
}

/// A process started the way an app starts one. It waits for the end of its input.
private final class WaitingChild {
    private let process = Process()
    private let input = Pipe()
    var isRunning: Bool { process.isRunning }

    init() throws {
        let root = ProcessInfo.processInfo.environment["SystemRoot"] ?? "C:\\Windows"
        process.executableURL = URL(fileURLWithPath: "\(root)\\System32\\findstr.exe")
        process.arguments = ["x"]
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
    }

    func stop() {
        process.terminate()
        process.waitUntilExit()
    }
}
#endif
