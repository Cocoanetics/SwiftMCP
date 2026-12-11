//
//  TCPConnectionReceiveOrderTests.swift
//  SwiftMCP
//
//  The client `TCPConnection` and `MCPServerProcess` must yield lines in the
//  order the server wrote them. A progress notification and the reply that follows it arrive as two
//  reads; when each read hopped into its own task before reaching the line
//  buffer, the reply could be framed first, and a line split across reads
//  could be spliced with another one.
//

#if Client && canImport(Network)
import Foundation
import Network
import Testing
@testable import SwiftMCP

@Suite("TCP client receive order", .serialized, .timeLimit(.minutes(1)))
struct TCPConnectionReceiveOrderTests {
    /// Every line is written in two halves, each its own segment, so the client
    /// sees many reads, some ending mid-line.
    @Test("Lines written in many segments are read whole and in order")
    func linesKeepTheirOrderAcrossReads() async throws {
        let expected = (1...2_000).map { #"{"jsonrpc":"2.0","method":"notifications/progress","params":{"n":\#($0)}}"# }
        let server = try await SegmentedLineServer(lines: expected)
        defer { server.stop() }

        let connection = TCPConnection(config: MCPServerTcpConfig(host: "127.0.0.1", port: server.port, timeout: 5))
        try await connection.start()
        var received: [String] = []
        for try await line in await connection.lines() {
            received.append(line)
            if received.count == expected.count { break }
        }
        await connection.stop()

        expectInOrder(received, expected)
    }

    /// The stdio connection framed its reads the same way.
    @Test("Lines written to a pipe in many chunks are read whole and in order", .enabled(if: isStdioProcessSupported))
    func pipeLinesKeepTheirOrder() async throws {
        let expected = (1...2_000).map { #"{"jsonrpc":"2.0","method":"notifications/progress","params":{"n":\#($0)}}"# }
        let input = Pipe()
        let output = Pipe()
        let connection = MCPServerProcess(stdin: input.fileHandleForWriting, stdout: output.fileHandleForReading)
        let writer = output.fileHandleForWriting
        let lines = await connection.lines()
        Thread.detachNewThread {
            for line in expected {
                let bytes = Data((line + "\n").utf8)
                let middle = bytes.startIndex + bytes.count / 2
                writer.write(bytes[..<middle])
                writer.write(bytes[middle...])
            }
        }
        var received: [String] = []
        for try await line in lines {
            received.append(line)
            if received.count == expected.count { break }
        }
        await connection.stop()

        expectInOrder(received, expected)
    }

    private func expectInOrder(_ received: [String], _ expected: [String]) {
        let firstMismatch = received.indices.first { received[$0] != expected[$0] }
        #expect(received.count == expected.count)
        #expect(firstMismatch == nil, "line \(firstMismatch ?? -1): \(firstMismatch.map { received[$0] } ?? "")")
    }
}

/// A loopback listener that writes `lines` to its first client, each line in
/// two segments, waiting for the stack to take one before writing the next.
private final class SegmentedLineServer: @unchecked Sendable {
    private let listener: NWListener
    let port: UInt16

    init(lines: [String]) async throws {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let queue = DispatchQueue(label: "SegmentedLineServer")
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            Task { await Self.write(lines, to: connection) }
        }
        self.listener = listener
        port = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, Error>) in
            let waiting = PortWait(continuation)
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if let port = listener.port?.rawValue { waiting.finish(.success(port)) }
                case .failed(let error):
                    waiting.finish(.failure(error))
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        listener.cancel()
    }

    /// Ends the wait for the listener's port once.
    private final class PortWait: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<UInt16, Error>?

        init(_ continuation: CheckedContinuation<UInt16, Error>) {
            self.continuation = continuation
        }

        func finish(_ result: Result<UInt16, Error>) {
            let waiting = lock.withLock { () -> CheckedContinuation<UInt16, Error>? in
                defer { continuation = nil }
                return continuation
            }
            waiting?.resume(with: result)
        }
    }

    private static func write(_ lines: [String], to connection: NWConnection) async {
        for line in lines {
            let bytes = Data((line + "\n").utf8)
            let middle = bytes.startIndex + bytes.count / 2
            for segment in [bytes[..<middle], bytes[middle...]] {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    connection.send(content: Data(segment), completion: .contentProcessed { _ in
                        continuation.resume()
                    })
                }
            }
        }
    }
}
#endif
