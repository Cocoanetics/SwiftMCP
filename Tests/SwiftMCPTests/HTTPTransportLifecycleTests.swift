//
//  HTTPTransportLifecycleTests.swift
//  SwiftMCP
//
//  Regression tests for #171 §4d: a failed or repeated `start()` leaked the
//  adapter's whole `EventLoopGroup` (coreCount threads + a kqueue descriptor),
//  and a second `start()` stranded the first listener unreachable while the
//  new bind failed EADDRINUSE against it.
//

#if Server
import Testing
import Foundation
// Re-exports FoundationNetworking where Foundation lacks URLSession (Linux,
// Android); `RequestChurn` below is compiled on every platform.
import SwiftCross
@testable import SwiftMCP

@Suite("HTTP transport lifecycle", .serialized)
struct HTTPTransportLifecycleTests {

    /// Whether swift-nio's selector can have the fault of #468. Only its Windows backend does,
    /// unless the build uses the patched commit (docs/windows-swift-nio.md). A test can't see which
    /// swift-nio it was built with, so whoever verified that says so with the variable.
    private static var selectorPollsClosedSockets: Bool {
        #if os(Windows)
        ProcessInfo.processInfo.environment["SWIFTMCP_PATCHED_SWIFT_NIO"] != "1"
        #else
        false
        #endif
    }

    @Test("start() is idempotent while running")
    func startIsIdempotent() async throws {
        let transport = HTTPSSETransport(server: Calculator(), host: "127.0.0.1", port: 0)
        try await transport.start()
        let boundPort = transport.port
        #expect(boundPort != 0)

        // A second start must be a no-op on the already-bound adapter — not a
        // new adapter racing the old one for the port.
        try await transport.start()
        #expect(transport.port == boundPort)

        try await transport.stop()
    }

    @Test("A failed bind leaves the transport stoppable and restartable")
    func failedBindLeavesTransportRestartable() async throws {
        // A test that runs beside this one can take the port between the stop and the restart. That can
        // happen once or twice, a transport that cannot restart fails every time.
        for attempt in 1... {
            let occupant = HTTPSSETransport(server: Calculator(), host: "127.0.0.1", port: 0)
            try await occupant.start()
            let occupiedPort = occupant.port

            let transport = HTTPSSETransport(server: Calculator(), host: "127.0.0.1", port: occupiedPort)
            await #expect(throws: (any Error).self) {
                try await transport.start()
            }

            // Nothing bound, so stop() must be safe...
            try await transport.stop()

            // ...and once the port frees up, the same instance can start.
            try await occupant.stop()
            do {
                try await transport.start()
            } catch TransportError.bindingFailed(_) where attempt < 5 {
                continue
            }
            #expect(transport.port == occupiedPort)
            try await transport.stop()
            return
        }
    }

    /// Regression for a shutdown race between the listener and the event loops.
    ///
    /// `shutdownGracefully` closes every loop concurrently, and the listener used
    /// to close only as part of that. A connection the still-open listener
    /// accepted onto a loop that had already finished closing was registered
    /// through `flatSubmit`, whose promise could then never be fulfilled — and
    /// NIO's debug-build leak check kills the process for it ("leaking promise
    /// created at NIOCore/EventLoop.swift"). A client that reconnects the moment
    /// its connection drops turns that into a plain `stop()` crash, so the
    /// adapter now closes the listener first and only then shuts the loops down.
    /// The test keeps connections arriving at the port throughout `stop()`.
    ///
    /// On the CPU-starved Android emulator the full load (#268) once ended the
    /// test process with exit code 1 mid-test, with no failure or crash text and
    /// no closing summary, so Android runs a lighter churn; Linux and macOS keep
    /// the full one. The time limit turns a hang into a reported failure.
    ///
    /// Skipped on Windows without the patched swift-nio that CI uses (#468, #474): the released
    /// `SelectorWSAPoll` can pass a socket it has already closed to `WSAPoll`, which then fails
    /// with 10038 (`WSAENOTSOCK`). That ends the event loop, and an assertion in
    /// `SelectableEventLoop.run()` takes the whole test process down. Remove the skip once a
    /// swift-nio release fixes this (apple/swift-nio#3706).
    @Test(
        "stop() under connection churn neither crashes nor accepts late connections",
        .disabled(
            if: Self.selectorPollsClosedSockets,
            "swift-nio can crash the test process: https://github.com/Cocoanetics/SwiftMCP/issues/468"
        ),
        .loopbackExclusive, .timeLimit(.minutes(3))
    )
    func stopUnderConnectionChurn() async throws {
        #if os(Android)
        let (iterations, churnThreads) = (5, 2)
        #else
        let (iterations, churnThreads) = (15, 4)
        #endif
        for _ in 0..<iterations {
            let transport = HTTPSSETransport(server: Calculator(), host: "127.0.0.1", port: 0)
            try await transport.start()
            let port = transport.port
            let churn = ConnectionChurn(port: port, threads: churnThreads)
            churn.start()
            // The time limit cancels this task: the churn threads ignore task
            // cancellation, so they and the transport are wound down on every exit.
            defer { churn.stop() }
            do {
                try await Task.sleep(nanoseconds: 2_000_000)
                try await transport.stop()
            } catch {
                try? await transport.stop()
                throw error
            }
            churn.stop()
            // The listener is gone before stop() returns: nothing accepts anymore.
            #expect(!ConnectionChurn.connectOnce(port: port))
        }
    }

    /// Regression for #220: an exclusive (churn) test never overlaps a shared one.
    @Test("Loopback gate keeps exclusive tests apart from shared ones", .loopbackShared)
    func gateSeparatesExclusiveFromShared() async throws {
        // This test is itself a shared holder, so the gate must not be exclusive.
        #expect(await LoopbackGate.shared.state.exclusive == false)
        #expect(await LoopbackGate.shared.state.shared >= 1)

        let gate = LoopbackGate()
        await gate.acquire(exclusive: false)
        let entered = HTTPTransportBox(false)
        let writer = Task {
            await gate.acquire(exclusive: true)
            entered.value = true
            await gate.release(exclusive: true)
        }
        // Wait until the writer is queued, so "not entered" shows it was blocked.
        for _ in 0..<1000 where await gate.waiterCount == 0 {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(await gate.waiterCount == 1)
        #expect(!entered.value, "exclusive acquire must wait for shared holders")
        await gate.release(exclusive: false)
        await writer.value
        #expect(entered.value)
    }

    /// Regression for #457: a time limit covers a test case, so a test that took the gate per
    /// case could run out of time while it waited for others.
    @Test("The wait for the loopback gate is not part of a test's time limit", .loopbackShared)
    func gateIsTakenOutsideTheTimeLimit() throws {
        let test = try #require(Test.current)
        let testCase = try #require(Test.Case.current)
        for trait in [LoopbackGateTrait.loopbackShared, .loopbackExclusive] {
            #expect(trait.scopeProvider(for: test, testCase: nil) != nil)
            #expect(trait.scopeProvider(for: test, testCase: testCase) == nil)
        }
    }

    /// Regression for #491: a free port can become the client's own, which looks like a listener.
    @Test("A socket connected to itself does not count as a listener")
    func selfConnectionIsNoListener() throws {
        let (socket, port) = try bindLoopbackSocket()
        defer { closeSocket(socket) }
        #expect(!connectToLoopback(socket, port: port))
    }

    #if os(Windows)
    /// Windows repeats a refused attempt for two seconds, which made the churn test above hold the
    /// gate for half a minute (#457). The best of three, because the machine can be busy.
    @Test("A refused loopback connection is reported at once")
    func refusedConnectionEndsAtOnce() throws {
        let endpoint = try RefusingEndpoint()
        defer { endpoint.stop() }
        var shortest = TimeInterval.infinity
        for _ in 0..<3 {
            let start = ProcessInfo.processInfo.systemUptime
            #expect(!ConnectionChurn.connectOnce(port: endpoint.target.port))
            shortest = min(shortest, ProcessInfo.processInfo.systemUptime - start)
        }
        #expect(shortest < 1)
    }
    #endif

    /// `run()` waits for the listener to close, and the caller's cancellation
    /// must not cut that short: a `run()` that returned on cancellation would
    /// leave the listener bound and the event loops running, with nothing left
    /// to stop them. Review of #219 caught the wait briefly becoming
    /// cancellable when it moved off the listener's close future.
    ///
    /// Exclusive like the churn test: another test's server could otherwise get the port right after
    /// `stop()` and answer the last connection attempt (#491).
    @Test(
        "Cancelling run() does not end it before the listener is closed",
        .loopbackExclusive, .timeLimit(.minutes(1))
    )
    func cancellingRunKeepsWaitingForTheListener() async throws {
        let transport = HTTPSSETransport(server: Calculator(), host: "127.0.0.1", port: 0)
        let finished = HTTPTransportBox(false)
        let runTask = Task {
            defer { finished.value = true }
            try await transport.run()
        }
        let bound = await HTTPTransportTestHelpers.waitForCondition { transport.port != 0 }
        #expect(bound)
        let port = transport.port

        runTask.cancel()
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(!finished.value, "run() keeps waiting past its cancellation while the listener is open")
        #expect(ConnectionChurn.connectOnce(port: port), "The listener is still bound")

        try await transport.stop()
        _ = await runTask.result
        #expect(finished.value)
        #expect(!ConnectionChurn.connectOnce(port: port))
    }

    /// Regression for a connection that outlives the listener (#218).
    ///
    /// Closing the listener first keeps new connections off a dying loop, but a
    /// client holding an SSE stream open across `stop()` kept touching its
    /// channel's loop from the handler task draining the stream — a write, the
    /// post-response check, the engine's `terminate()` — and a touch after
    /// `shutdownGracefully` had closed that loop was NIO's "Cannot schedule
    /// tasks on an EventLoop that has already shut down", announced to become a
    /// forced crash. The adapter now closes every accepted connection and waits
    /// for its handler task before the loops go down; this holds a stream open
    /// across `stop()` and checks the stream ends and the stop stays prompt (the
    /// cancelled drain loop ends the task, not the quiesce timeout).
    @Test("stop() with a live SSE stream closes it before the event loops go down")
    func stopWithLiveSSEStream() async throws {
        #if canImport(FoundationNetworking)
        return
        #else
        for _ in 0..<5 {
            let (transport, baseURL) = try await HTTPTransportTestHelpers.startTransport()
            let urlSession = URLSession.forTest()
            let (sessionID, _) = try await HTTPTransportTestHelpers.initializeSession(
                url: baseURL.appendingPathComponent("mcp"), urlSession: urlSession
            )
            let request = HTTPTransportTestHelpers.generalSSERequest(
                url: baseURL.appendingPathComponent("mcp"), sessionID: sessionID
            )
            let capture = HTTPTransportTestHelpers.openStreamingRequest(request, urlSession: urlSession)
            let opened = await HTTPTransportTestHelpers.waitForCondition {
                capture.response.value?.statusCode == 200
            }
            #expect(opened, "The SSE stream opened before stop()")

            let started = DispatchTime.now().uptimeNanoseconds
            try await transport.stop()
            let elapsed = TimeInterval(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000_000
            #expect(
                elapsed < NIOHTTPServerAdapter.slowHandlerWarningDelay,
                "stop() ended the drain loop by cancellation instead of waiting on it"
            )

            // The connection was closed server-side: the client's stream ends
            // on its own, without the watchdog having to cancel the read.
            let timedOut = HTTPTransportBox(false)
            let watchdog = Task {
                try await Task.sleep(nanoseconds: 10_000_000_000)
                timedOut.value = true
                capture.task.cancel()
            }
            _ = await capture.task.result
            watchdog.cancel()
            #expect(!timedOut.value, "stop() closed the SSE connection")
        }
        #endif
    }

    /// The issue's own shape (#218): a client that re-initializes the moment its
    /// connection drops, so an `initialize` — answered on an SSE-framed response
    /// stream — is in flight on an accepted connection while `stop()` runs. Its
    /// drain loop writes the stream's end, and its post-response check executes
    /// on the loop, after the response completes; before the quiesce, either
    /// could land on a loop `shutdownGracefully` had already closed.
    @Test("stop() under request churn neither crashes nor leaves a late response to a closed loop", .loopbackExclusive)
    func stopUnderRequestChurn() async throws {
        #if canImport(FoundationNetworking)
        return
        #else
        for _ in 0..<10 {
            let (transport, baseURL) = try await HTTPTransportTestHelpers.startTransport()
            let churn = RequestChurn(url: baseURL.appendingPathComponent("mcp"), workers: 4)
            churn.start()
            try await Task.sleep(nanoseconds: 20_000_000)
            try await transport.stop()
            await churn.stop()
        }
        #endif
    }
}

/// Issues `initialize` requests back to back from several tasks until stopped,
/// so responses are completing on accepted connections throughout `stop()`.
private final class RequestChurn: @unchecked Sendable {
    private let url: URL
    private let workerCount: Int
    private let lock = NSLock()
    private var stopped = false
    private var workers: [Task<Void, Never>] = []

    init(url: URL, workers: Int) {
        self.url = url
        self.workerCount = workers
    }

    func start() {
        workers = (0..<workerCount).map { _ in
            Task { [self] in
                let urlSession = URLSession.forTest()
                while !isStopped {
                    guard let request = try? HTTPTransportTestHelpers.streamablePOSTRequest(
                        url: url, message: HTTPTransportTestHelpers.initializeRequest()
                    ) else { return }
                    _ = try? await HTTPTransportTestHelpers.readFiniteSSEResponse(request, urlSession: urlSession)
                }
            }
        }
    }

    func stop() async {
        lock.withLock { stopped = true }
        for worker in workers {
            await worker.value
        }
    }

    private var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }
}

/// Opens and closes TCP connections to a loopback port from plain threads
/// (blocking socket calls stay off the cooperative pool) until stopped.
///
/// The churn is brief on purpose: every connection it closes parks an ephemeral
/// port in TIME_WAIT for a while, and tens of thousands of them would starve the
/// later loopback tests of source ports.
private final class ConnectionChurn: @unchecked Sendable {
    private let port: Int
    private let threadCount: Int
    private let lock = NSLock()
    private var stopped = false

    init(port: Int, threads: Int) {
        self.port = port
        self.threadCount = threads
    }

    func start() {
        for _ in 0..<threadCount {
            let thread = Thread { [self] in
                while !isStopped {
                    _ = Self.connectOnce(port: port)
                }
            }
            thread.start()
        }
    }

    func stop() {
        lock.lock()
        stopped = true
        lock.unlock()
    }

    private var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    /// One blocking connect to 127.0.0.1:`port`; `true` when the handshake
    /// completed, i.e. a listener accepted it.
    static func connectOnce(port: Int) -> Bool {
        guard let socket = try? openStreamSocket() else { return false }
        defer { closeSocket(socket) }
        return connectToLoopback(socket, port: port)
    }
}
#endif
