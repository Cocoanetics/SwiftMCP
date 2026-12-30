#if Server
import Foundation
import Testing
@testable import SwiftMCP

@Suite("Loopback gate isolation", .tags(.unit), .timeLimit(.minutes(1)))
struct LoopbackGateIsolationTests {
    @Test("Queued exclusive holders enter one at a time before a shared follower", arguments: [false, true])
    func exclusiveHandoff(initialExclusive: Bool) async throws {
        let gate = LoopbackGate()
        await gate.acquire(exclusive: initialExclusive)
        let first = Task { await gate.acquire(exclusive: true) }
        try await waitForWaiters(1, on: gate)
        let second = Task { await gate.acquire(exclusive: true) }
        try await waitForWaiters(2, on: gate)
        let shared = Task { await gate.acquire(exclusive: false) }
        try await waitForWaiters(3, on: gate)

        await gate.release(exclusive: initialExclusive)
        await first.value
        // release() has finished draining the queue. These assertions need no
        // scheduling delay: the second exclusive must still be queued.
        #expect(await gate.waiterCount == 2)
        #expect(await gate.state.exclusive)
        #expect(await gate.state.shared == 0)

        await gate.release(exclusive: true)
        await second.value
        #expect(await gate.waiterCount == 1)
        #expect(await gate.state.exclusive)
        #expect(await gate.state.shared == 0)

        await gate.release(exclusive: true)
        await shared.value
        #expect(await gate.waiterCount == 0)
        #expect(await gate.state.exclusive == false)
        #expect(await gate.state.shared == 1)
        await gate.release(exclusive: false)
    }

    private func waitForWaiters(_ count: Int, on gate: LoopbackGate) async throws {
        for _ in 0..<1000 where await gate.waiterCount != count {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        try #require(await gate.waiterCount == count)
    }
}
#endif
