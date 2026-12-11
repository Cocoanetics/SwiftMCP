//
//  BonjourRoundTripTests.swift
//  SwiftMCP
//
//  The test that would have caught #162.
//
//  Every unit test around Bonjour is offline — constructor checks and pure string
//  derivation — so a client and a server can drift into browsing and advertising
//  different things while every test stays green. That is exactly what happened:
//  a service-type change split the two sides, and the only symptom in the field
//  was a discovery timeout that pointed at the wrong component.
//
//  These tests put a real registration on the wire and browse for it with the
//  real client path.
//

#if Server && Client && canImport(Network)
import Testing
import Foundation
import Network
@testable import SwiftMCP

// The time limit only guards against a hang; readiness itself is awaited as an event.
@Suite("Bonjour round trip", .serialized, .timeLimit(.minutes(1)))
struct BonjourRoundTripTests {
    /// A name no other test run or real daemon on this machine will publish.
    private func uniqueBaseName() -> String {
        "SwiftMCPTest-\(UUID().uuidString.prefix(8))"
    }

    /// Runs `body` against a started transport, then always tears it down.
    ///
    /// Waits on the actual readiness signal — the advertisement being published,
    /// resolved name included — rather than polling against a guessed deadline.
    /// Readiness is listener-ready, then mDNSResponder's confirmation (or its
    /// fallback); on a loaded CI runner that chain outran a 3 s poll, which then
    /// fell through with the name still unset (#341).
    private func withTransport(
        scope: DiscoveryScope,
        _ body: (TCPBonjourTransport, String) async throws -> Void
    ) async throws {
        let base = uniqueBaseName()
        let transport = TCPBonjourTransport(server: StructCalculator(), instanceName: base, scope: scope)
        try await transport.start()

        do {
            try await transport.state.waitUntilAdvertised()
            try await body(transport, base)
        } catch {
            try? await transport.stop()
            throw error
        }
        try await transport.stop()
    }

    @Test("A local-user server is found by a local-user client")
    func localUserRoundTrip() async throws {
        try await withTransport(scope: .localUser) { transport, base in
            #expect(transport.port != nil)
            #expect(transport.resolvedInstanceName != nil)

            // The whole point: the client derives the same advertised name from
            // the same base name, with no shared state beyond the base string.
            let config = MCPServerTcpConfig(instanceName: base, scope: .localUser, timeout: 5)
            let connection = TCPConnection(config: config)
            try await connection.start()
            await connection.stop()
        }
    }

    @Test("A local-machine server is found by a local-machine client")
    func localMachineRoundTrip() async throws {
        try await withTransport(scope: .localMachine) { _, base in
            let config = MCPServerTcpConfig(instanceName: base, scope: .localMachine, timeout: 5)
            let connection = TCPConnection(config: config)
            try await connection.start()
            await connection.stop()
        }
    }

    @Test("The advertised name is the one the scope derives")
    func advertisedNameMatchesScope() async throws {
        try await withTransport(scope: .localUser) { transport, base in
            #expect(transport.advertisedInstanceName == DiscoveryScope.localUser.instanceName(for: base))
            // No conflict is possible on a unique base name, so the registered
            // name should come back unchanged rather than renamed.
            #expect(transport.resolvedInstanceName == transport.advertisedInstanceName)
        }
    }

    @Test("The TXT record is readable for a local-scope service")
    func localScopeTXTIsResolvable() async throws {
        // NWBrowser cannot deliver TXT for a local-only registration, so this
        // goes through the resolver. If that path regresses, TXT silently
        // becomes unavailable at exactly the scope that is the default.
        try await withTransport(scope: .localUser) { transport, _ in
            let record = await BonjourTXTResolver.resolve(
                instanceName: transport.advertisedInstanceName, scope: .localUser, timeout: 2
            )
            let resolved = try #require(record)
            #expect(resolved.serverName == StructCalculator().serverName)
            #expect(resolved.processID == ProcessIdentity.processID)
            #expect(resolved.isPublisherAlive == true)
        }
    }

    @Test("A wrong name is reported as not-found, not as a hang")
    func wrongNameFailsFast() async throws {
        try await withTransport(scope: .localUser) { _, base in
            let config = MCPServerTcpConfig(instanceName: base + "-absent", scope: .localUser, timeout: 1)
            let connection = TCPConnection(config: config)
            await #expect(throws: MCPServerProxyError.self) {
                try await connection.start()
            }
            await connection.stop()
        }
    }

    @Test("A scope mismatch does not silently resolve")
    func scopeMismatchIsNotFound() async throws {
        // A local-only registration must not be reachable by a client browsing
        // the network scope — if it were, "advertise no wider than you serve"
        // would be a comment rather than a property.
        try await withTransport(scope: .localUser) { _, base in
            let config = MCPServerTcpConfig(instanceName: base, scope: .localNetwork, timeout: 1)
            let connection = TCPConnection(config: config)
            await #expect(throws: MCPServerProxyError.self) {
                try await connection.start()
            }
            await connection.stop()
        }
    }
}

/// The ordering #341 tripped over, driven step by step instead of by timing:
/// a ready listener (port bound) is not yet an advertised one.
///
/// As above, the time limit only guards against a hang: a real transport whose
/// advertisement never comes is cancelled, which releases the wait and runs teardown.
@Suite("Bonjour advertisement readiness", .timeLimit(.minutes(1)))
struct BonjourAdvertisementReadinessTests {
    /// Runs `body` against a running state whose listener is never started (the
    /// state machine only needs one to own), then always stops it. Stopping
    /// releases any waiter a test spawned, so an early exit — a failed
    /// expectation or the time limit's cancellation — leaves nothing parked.
    private func withRunningState(
        _ body: (TCPBonjourTransport.TransportState, UInt64) async throws -> Void
    ) async throws {
        let state = TCPBonjourTransport.TransportState()
        let generation = await state.start(listener: try NWListener(using: .tcp))
        do {
            try await body(state, generation)
        } catch {
            await state.stop()
            throw error
        }
        await state.stop()
    }

    /// Suspends until `count` callers wait on the advertisement. No clock: the
    /// waiter registers on the actor, so yielding until it shows up is exact.
    /// `Task.yield()` ignores cancellation, so check it here: if a waiter never
    /// registers, the time limit's cancellation must end this loop with an error.
    private func awaitWaiters(_ count: Int, on state: TCPBonjourTransport.TransportState) async throws {
        while await state.pendingAdvertisementWaiters < count {
            try Task.checkCancellation()
            await Task.yield()
        }
    }

    @Test("A ready listener does not release waiters before the name is published")
    func readyIsNotAdvertised() async throws {
        try await withRunningState { state, generation in
            _ = await state.listenerReady(generation: generation)

            let waiter = Task { try await state.waitUntilAdvertised() }
            try await awaitWaiters(1, on: state)
            // The CI failure's state: listener ready, name not yet published.
            #expect(await state.isAdvertised == false)
            #expect(await state.pendingAdvertisementWaiters == 1)

            await state.markAdvertised(generation: generation)
            try await waiter.value
            #expect(await state.pendingAdvertisementWaiters == 0)
            // Later callers return at once.
            try await state.waitUntilAdvertised()
        }
    }

    @Test("A stale generation cannot vouch for the current listener")
    func staleGenerationIsIgnored() async throws {
        try await withRunningState { state, generation in
            let current = try #require(
                await state.replaceListener(try NWListener(using: .tcp), expectedGeneration: generation)
            )

            await state.markAdvertised(generation: generation)
            #expect(await state.isAdvertised == false)

            await state.markAdvertised(generation: current)
            #expect(await state.isAdvertised == true)
        }
    }

    @Test("Stopping releases waiters with an error instead of leaving them parked")
    func stopReleasesWaiters() async throws {
        try await withRunningState { state, _ in
            let waiter = Task { try await state.waitUntilAdvertised() }
            try await awaitWaiters(1, on: state)

            await state.stop()
            await #expect(throws: CancellationError.self) { try await waiter.value }
            // Not running: waiting fails at once rather than hanging.
            await #expect(throws: CancellationError.self) { try await state.waitUntilAdvertised() }
        }
    }

    @Test("Cancelling a waiter resumes it, so a time limit can end the wait")
    func cancellationReleasesWaiter() async throws {
        try await withRunningState { state, _ in
            let waiter = Task { try await state.waitUntilAdvertised() }
            try await awaitWaiters(1, on: state)

            waiter.cancel()
            await #expect(throws: CancellationError.self) { try await waiter.value }
            #expect(await state.pendingAdvertisementWaiters == 0)
            // Only the cancelled waiter went; the transport still runs unadvertised.
            #expect(await state.running() == true)
            #expect(await state.isAdvertised == false)
        }
    }

    @Test("A task cancelled before it waits does not register a waiter")
    func cancelledBeforeWaitingThrows() async throws {
        try await withRunningState { state, _ in
            let waiter = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                try await state.waitUntilAdvertised()
            }
            await #expect(throws: CancellationError.self) { try await waiter.value }
            #expect(await state.pendingAdvertisementWaiters == 0)
        }
    }

    @Test("A terminal failure is what stopped waiters see")
    func terminalFailureReachesWaiters() async throws {
        try await withRunningState { state, _ in
            let waiter = Task { try await state.waitUntilAdvertised() }
            try await awaitWaiters(1, on: state)

            await state.failTerminally(TransportError.bindingFailed("listener died"))
            await #expect(throws: TransportError.self) { try await waiter.value }
        }
    }

    @Test("A real local-user transport publishes its name before it reports advertised")
    func realTransportPublishesNameFirst() async throws {
        let transport = TCPBonjourTransport(
            server: StructCalculator(), instanceName: "SwiftMCPTest-\(UUID().uuidString.prefix(8))", scope: .localUser
        )
        try await transport.start()
        do {
            try await transport.state.waitUntilAdvertised()
            #expect(transport.port != nil)
            #expect(transport.resolvedInstanceName != nil)
        } catch {
            try? await transport.stop()
            throw error
        }
        try await transport.stop()
        #expect(await transport.state.isAdvertised == false)
    }
}
#endif
