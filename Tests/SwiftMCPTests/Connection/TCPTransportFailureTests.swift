//
//  TCPTransportFailureTests.swift
//  SwiftMCP
//
//  Failure-mode regression tests for #171: a dead listener must fail `run()`
//  instead of parking it (§2), registration is refused around `stop()` (§4b),
//  and the descriptor watchdog's accounting is sane (§3). The connection
//  teardown behavior lives in `TCPTransportTeardownTests`.
//

#if Server && canImport(Network)
import Testing
import Foundation
import Network
@testable import SwiftMCP

@Suite("TCP transport failure modes", .serialized)
struct TCPTransportFailureTests {

    private func uniqueBaseName() -> String {
        "SwiftMCPTest-\(UUID().uuidString.prefix(8))"
    }

    // MARK: - §2: a dead listener must fail run(), not park it

    @Test("run() throws when the listener fails unrecoverably")
    func runThrowsOnListenerFailure() async throws {
        // Occupy a loopback port so the transport's listener fails its bind.
        // NWListener fails *asynchronously*: start() reports success first, and
        // before the fix the failure was logged and swallowed — run() parked
        // forever with the embedder believing the server was up.
        let blocker = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(blocker) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bindResult = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(blocker, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        #expect(bindResult == 0)
        #expect(listen(blocker, 1) == 0)

        var boundAddress = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &boundAddress) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                _ = getsockname(blocker, $0, &length)
            }
        }
        let occupiedPort = UInt16(bigEndian: boundAddress.sin_port)

        let transport = TCPBonjourTransport(
            server: StructCalculator(),
            instanceName: uniqueBaseName(),
            scope: .localUser,
            port: occupiedPort
        )

        await #expect(throws: (any Error).self) {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    try await transport.run()
                }
                group.addTask {
                    try await Task.sleep(nanoseconds: 15_000_000_000)
                    try? await transport.stop()  // unblock run() if it wedged
                    Issue.record("run() did not throw within 15s of the listener failing")
                }
                try await group.next()
                group.cancelAll()
            }
        }
    }

    // MARK: - §4b: accepts racing stop()

    @Test("A connection registered after stop() is refused")
    func connectionAfterStopIsRefused() async throws {
        let transport = TCPBonjourTransport(
            server: StructCalculator(), instanceName: uniqueBaseName(), scope: .localUser
        )

        let connection = NWConnection(
            host: "127.0.0.1", port: .init(rawValue: 9)!, using: .tcp
        )
        defer { connection.cancel() }

        // Never started: not running, so registration must be refused.
        let refusedBeforeStart = await transport.state.addConnection(
            id: UUID(), connection: connection, tasks: ConnectionTaskTracker(),
            output: ConnectionOutput(stallTimeout: nil, queue: .global()) {}
        )
        #expect(refusedBeforeStart == false)

        try await transport.start()
        let id = UUID()
        let acceptedWhileRunning = await transport.state.addConnection(
            id: id, connection: connection, tasks: ConnectionTaskTracker(),
            output: ConnectionOutput(stallTimeout: nil, queue: .global()) {}
        )
        #expect(acceptedWhileRunning == true)

        try await transport.stop()
        #expect(await transport.state.connection(for: id) == nil)

        let refusedAfterStop = await transport.state.addConnection(
            id: UUID(), connection: connection, tasks: ConnectionTaskTracker(),
            output: ConnectionOutput(stallTimeout: nil, queue: .global()) {}
        )
        #expect(refusedAfterStop == false)
    }

    // MARK: - §3: descriptor accounting

    #if os(macOS)
    /// In a process of its own: the suites that run beside this one open and close
    /// hundreds of descriptors while the scan goes on.
    @Test("descriptorUsage counts live descriptors")
    func descriptorUsageCountsLiveDescriptors() async {
        await #expect(processExitsWith: .success) {
            let before = try #require(TCPBonjourTransport.descriptorUsage())
            #expect(before.used > 0)
            #expect(before.used <= before.limit)

            // Fifty pipes: a hundred descriptors that F_GETFD must see. They go with the process.
            for _ in 0..<50 {
                var ends: [Int32] = [-1, -1]
                let isOpen = pipe(&ends) == 0
                try #require(isOpen, "pipe() failed with errno \(errno)")
            }
            let after = try #require(TCPBonjourTransport.descriptorUsage())
            #expect(after.used >= before.used + 100)
        }
    }
    #endif
}

@Suite("TCP line partitioning")
struct TCPLinePartitioningTests {

    @Test("Cancellation notifications are split out; lookalikes stay put")
    func partitionCancellations() {
        let cancel = #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":1}}"#
        let request = #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"hang","arguments":{}}}"#
        // Contains the substring but is a request — must not be reordered.
        let lookalike = #"{"jsonrpc":"2.0","id":2,"method":"tools/call","#
            + #""params":{"name":"echo","arguments":{"text":"notifications/cancelled"}}}"#
        let garbage = "not json notifications/cancelled"

        let (cancellations, rest) = TCPBonjourTransport.partitionCancellations(
            [request, lookalike, cancel, garbage]
        )
        #expect(cancellations == [cancel])
        #expect(rest == [request, lookalike, garbage])
    }

    @Test("Batches without cancellations pass through untouched")
    func noCancellations() {
        let lines = ["one", "two"]
        let (cancellations, rest) = TCPBonjourTransport.partitionCancellations(lines)
        #expect(cancellations.isEmpty)
        #expect(rest == lines)
    }
}
#endif
