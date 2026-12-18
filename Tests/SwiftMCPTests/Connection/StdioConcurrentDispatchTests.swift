import Testing
import Foundation
@testable import SwiftMCP

#if Server
/// Decoupled stdio dispatch over real pipes with a barrier-holding dispatcher:
/// orderings are asserted from the dispatcher's own event log and held requests,
/// never from how fast something replied.
@Suite("Stdio dispatch policy")
struct StdioConcurrentDispatchTests {
    @Test("Decoupled stdio stays sequential unless concurrency is chosen")
    func sequentialIsTheDefault() {
        #expect(StdioTransport().dispatchPolicy == .sequential)
        #expect(StdioTransport(server: StructCalculator()).dispatchPolicy == .sequential)
    }

    @Test("Sequential dispatch handles a later request only after the held one")
    func sequentialHoldsLaterRequests() async throws {
        let harness = StdioHarness(policy: .sequential)
        harness.start()
        harness.sendHandshake()
        harness.send(
            StdioHarness.request(id: "slow", method: "slow"),
            StdioHarness.request(id: "fast", method: "fast")
        )
        await waitUntil("the slow request to be held") { harness.dispatcher.barrier.held == [.string("slow")] }
        harness.dispatcher.barrier.release(.string("slow"))
        await waitUntil("the fast reply") { harness.output.replies(to: .string("fast")) == 1 }
        await harness.finish()

        let dispatcher = harness.dispatcher
        let slowExit = try #require(dispatcher.index(of: "exit slow slow"))
        let fastEnter = try #require(dispatcher.index(of: "enter fast fast"))
        #expect(slowExit < fastEnter)
        #expect(harness.output.replyIDs == [.integer(1), .string("slow"), .string("fast")])
    }

    @Test("Several slow requests are all in flight and a later fast one replies meanwhile")
    func concurrentRequestsOverlap() async {
        let harness = StdioHarness(policy: .concurrentAfterInitialization())
        harness.start()
        harness.sendHandshake()
        let slow: [JSONRPCID] = [.string("a"), .string("b"), .string("c")]
        harness.send(
            StdioHarness.request(id: "a", method: "slow"),
            StdioHarness.request(id: "b", method: "slow"),
            StdioHarness.request(id: "c", method: "slow")
        )
        // Every slow request enters before any is released.
        await waitUntil("all three slow requests to be held") { harness.dispatcher.barrier.held == Set(slow) }

        harness.send(StdioHarness.request(id: "fast", method: "fast"))
        await waitUntil("the fast reply") { harness.output.replies(to: .string("fast")) == 1 }
        #expect(harness.dispatcher.barrier.held == Set(slow))
        #expect(slow.allSatisfy { harness.output.replies(to: $0) == 0 })

        for id in slow.reversed() {
            harness.dispatcher.barrier.release(id)
        }
        await waitUntil("every slow reply") { slow.allSatisfy { harness.output.replies(to: $0) == 1 } }
        await harness.finish()

        // Each id is answered exactly once, every line a whole message.
        let ids = harness.output.replyIDs
        #expect(ids.count == 5)
        #expect(Set(ids) == Set(slow + [.integer(1), .string("fast")]))
        #expect(harness.transport.inFlightRequests.count == 0)
    }

    @Test("initialize and its follow-ups piped in one write never race")
    func handshakeStaysOrdered() async {
        let harness = StdioHarness(policy: .concurrentAfterInitialization())
        harness.start()
        // Before `notifications/initialized` nothing may run concurrently.
        harness.send(
            StdioHarness.request(id: 1, method: "initialize"),
            StdioHarness.request(id: "early", method: "slow"),
            StdioHarness.request(id: "next", method: "fast"),
            StdioHarness.initialized,
            StdioHarness.request(id: "after", method: "fast")
        )
        await waitUntil("the early request to be held") { harness.dispatcher.barrier.held == [.string("early")] }
        harness.dispatcher.barrier.release(.string("early"))
        await waitUntil("the last reply") { harness.output.replies(to: .string("after")) == 1 }
        await harness.finish()

        #expect(harness.dispatcher.events == [
            "enter initialize 1", "exit initialize 1",
            "enter slow early", "released slow early", "exit slow early",
            "enter fast next", "exit fast next",
            "notify notifications/initialized",
            "enter fast after", "exit fast after"
        ])
        #expect(harness.output.replyIDs == [.integer(1), .string("early"), .string("next"), .string("after")])
    }

    @Test("A discover-first modern host goes concurrent after server/discover")
    func discoverFirstGoesConcurrent() async {
        let harness = StdioHarness(policy: .concurrentAfterInitialization())
        harness.start()
        harness.send(StdioHarness.request(id: "discover", method: "server/discover"))
        await waitUntil("the discover reply") { harness.output.replies(to: .string("discover")) == 1 }
        harness.send(StdioHarness.request(id: "slow", method: "slow"))
        await waitUntil("the slow request to be held") { harness.dispatcher.barrier.held == [.string("slow")] }

        harness.send(StdioHarness.request(id: "fast", method: "fast"))
        await waitUntil("the fast reply") { harness.output.replies(to: .string("fast")) == 1 }
        #expect(harness.output.replies(to: .string("slow")) == 0)

        harness.dispatcher.barrier.release(.string("slow"))
        await waitUntil("the slow reply") { harness.output.replies(to: .string("slow")) == 1 }
        await harness.finish()
    }

    @Test("A modern request carrying _meta.protocolVersion opens concurrent dispatch")
    func modernRequestGoesConcurrent() async {
        let harness = StdioHarness(policy: .concurrentAfterInitialization())
        harness.start()
        harness.send(StdioHarness.modernRequest(id: "first", method: "fast"))
        await waitUntil("the first reply") { harness.output.replies(to: .string("first")) == 1 }
        harness.send(StdioHarness.modernRequest(id: "slow", method: "slow"))
        await waitUntil("the slow request to be held") { harness.dispatcher.barrier.held == [.string("slow")] }

        harness.send(StdioHarness.modernRequest(id: "fast", method: "fast"))
        await waitUntil("the fast reply") { harness.output.replies(to: .string("fast")) == 1 }
        #expect(harness.output.replies(to: .string("slow")) == 0)

        harness.dispatcher.barrier.release(.string("slow"))
        await waitUntil("the slow reply") { harness.output.replies(to: .string("slow")) == 1 }
        await harness.finish()
    }

    @Test("A legacy ping or failed request does not open concurrent dispatch")
    func unversionedRequestsStaySequential() {
        var handshake = StdioHandshake()
        let ping = JSONRPCMessage.request(id: 1, method: "ping")
        handshake.observe([ping], replies: [.response(id: .integer(1), result: .object([:]))])
        #expect(!handshake.isReady)

        let discover = JSONRPCMessage.request(id: 2, method: "server/discover")
        handshake.observe([discover], replies: [
            .errorResponse(.init(id: .integer(2), error: .init(code: -32601, message: "Method not found")))
        ])
        #expect(!handshake.isReady)

        handshake.observe([discover], replies: [.response(id: .integer(2), result: .object([:]))])
        #expect(handshake.isReady)
    }

    @Test("A cancellation reaches its held request without waiting behind it")
    func cancellationIsolatesOneRequest() async {
        let harness = StdioHarness(policy: .concurrentAfterInitialization())
        harness.start()
        harness.sendHandshake()
        harness.send(
            StdioHarness.request(id: "doomed", method: "slow"),
            StdioHarness.request(id: "kept", method: "slow")
        )
        await waitUntil("both requests to be held") {
            harness.dispatcher.barrier.held == [.string("doomed"), .string("kept")]
        }

        harness.send(StdioHarness.cancel("doomed"))
        await waitUntil("the doomed request to be cancelled") {
            harness.dispatcher.index(of: "cancelled slow doomed") != nil
        }
        #expect(harness.dispatcher.barrier.held == [.string("kept")])

        harness.dispatcher.barrier.release(.string("kept"))
        await waitUntil("the kept reply") { harness.output.replies(to: .string("kept")) == 1 }
        await harness.finish()

        #expect(harness.output.replies(to: .string("doomed")) == 0)
        #expect(harness.output.replies(to: .string("kept")) == 1)
    }

    @Test("EOF lets an in-flight request finish and reply before run() returns")
    func eofDrainsInFlightRequests() async {
        let harness = StdioHarness(policy: .concurrentAfterInitialization(eofDrainTimeout: 60))
        harness.start()
        harness.sendHandshake()
        harness.send(StdioHarness.request(id: "late", method: "slow"))
        await waitUntil("the request to be held") { harness.dispatcher.barrier.held == [.string("late")] }

        harness.closeInput()
        // The barrier still holds the request, so run() cannot have settled it.
        #expect(!harness.hasReturned)
        harness.dispatcher.barrier.release(.string("late"))
        await harness.finish()

        #expect(harness.output.replies(to: .string("late")) == 1)
        #expect(harness.dispatcher.index(of: "released slow late") != nil)
        #expect(harness.transport.inFlightRequests.count == 0)
    }

    @Test("EOF cancels a request that outlives the drain timeout")
    func eofCancelsAfterDrainTimeout() async {
        let harness = StdioHarness(policy: .concurrentAfterInitialization(eofDrainTimeout: 0.05))
        harness.start()
        harness.sendHandshake()
        harness.send(StdioHarness.request(id: "stuck", method: "slow"))
        await waitUntil("the request to be held") { harness.dispatcher.barrier.held == [.string("stuck")] }

        await harness.finish()

        #expect(harness.dispatcher.index(of: "cancelled slow stuck") != nil)
        #expect(harness.output.replies(to: .string("stuck")) == 0)
        #expect(harness.transport.inFlightRequests.count == 0)
    }

    @Test("stop() cancels in-flight requests while stdin is still open")
    func stopCancelsInFlightRequests() async throws {
        let harness = StdioHarness(policy: .concurrentAfterInitialization(eofDrainTimeout: 60))
        harness.start()
        harness.sendHandshake()
        harness.send(StdioHarness.request(id: "running", method: "slow"))
        await waitUntil("the request to be held") { harness.dispatcher.barrier.held == [.string("running")] }

        try await harness.transport.stop()
        await waitUntil("the request to be cancelled") {
            harness.dispatcher.index(of: "cancelled slow running") != nil
        }
        await waitUntil("the request task to finish") { harness.transport.inFlightRequests.count == 0 }
        await harness.finish()

        #expect(harness.output.replies(to: .string("running")) == 0)
    }

    @Test("EOF fails a request's pending server→client round-trip so it unwinds")
    func eofFailsPendingClientRequests() async {
        let harness = StdioHarness(policy: .concurrentAfterInitialization(eofDrainTimeout: 0.05))
        harness.start()
        harness.sendHandshake()
        harness.send(StdioHarness.request(id: "asking", method: "ask"))
        await waitUntil("the server→client request") { harness.output.outboundRequestMethods == ["roots/list"] }

        // No answer can come once stdin is closed; the round-trip must fail.
        await harness.finish()

        #expect(harness.dispatcher.index(of: "failed ask asking") != nil)
        #expect(harness.output.replies(to: .string("asking")) == 0)
        #expect(harness.transport.inFlightRequests.count == 0)
    }

    @Test("stop() admits no request read after it")
    func stopRefusesLaterRequests() async throws {
        let harness = StdioHarness(policy: .concurrentAfterInitialization(eofDrainTimeout: 60))
        harness.start()
        harness.sendHandshake()
        await waitUntil("the session to be ready") {
            harness.dispatcher.index(of: "notify notifications/initialized") != nil
        }

        // The read loop is blocked on stdin when stop() comes; the request it
        // reads next arrives after shutdown began.
        try await harness.transport.stop()
        harness.send(StdioHarness.request(id: "late", method: "slow"))
        await harness.finish()

        #expect(harness.dispatcher.index(of: "enter slow late") == nil)
        #expect(harness.output.replies(to: .string("late")) == 0)
        #expect(harness.transport.inFlightRequests.count == 0)
        #expect(harness.transport.inFlightRequests.spawn {} == false)
    }

    @Test("stop() fails a request's pending server→client round-trip while stdin is open")
    func stopFailsPendingClientRequests() async throws {
        let harness = StdioHarness(policy: .concurrentAfterInitialization(eofDrainTimeout: 60))
        harness.start()
        harness.sendHandshake()
        harness.send(StdioHarness.request(id: "asking", method: "ask"))
        await waitUntil("the server→client request") { harness.output.outboundRequestMethods == ["roots/list"] }

        // stdin stays open: the read loop is blocked, so stop() itself must settle it.
        try await harness.transport.stop()
        await waitUntil("the round-trip to fail") { harness.dispatcher.index(of: "failed ask asking") != nil }
        await waitUntil("the request task to finish") { harness.transport.inFlightRequests.count == 0 }
        await harness.finish()

        #expect(harness.output.replies(to: .string("asking")) == 0)
    }

    @Test("Cancelling run() while it drains at EOF stops waiting")
    func cancelledDrainStopsWaiting() async {
        let harness = StdioHarness(policy: .concurrentAfterInitialization(eofDrainTimeout: 60))
        harness.start()
        harness.sendHandshake()
        harness.send(StdioHarness.request(id: "held", method: "slow"))
        await waitUntil("the request to be held") { harness.dispatcher.barrier.held == [.string("held")] }

        // Without a cancellation-aware drain, run() would wait out the 60 s timeout.
        harness.closeInput()
        harness.cancelRun()
        await waitUntil("run() to return") { harness.hasReturned }
        await waitUntil("the request to be cancelled") { harness.dispatcher.index(of: "cancelled slow held") != nil }
        await harness.finish()

        #expect(harness.output.replies(to: .string("held")) == 0)
    }
}
#endif
