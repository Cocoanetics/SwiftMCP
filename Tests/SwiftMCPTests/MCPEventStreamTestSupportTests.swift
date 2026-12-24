#if Server
import Foundation
import Testing
@testable import SwiftMCP

/// The events/stream suites' time limits end a test only if its waits stop when
/// the test is cancelled; one that ignored it would hang the whole run (#403).
@Suite("MCPEvent: events/stream test waits", .timeLimit(.minutes(1)))
struct MCPEventStreamTestSupportTests {
    private actor Tally {
        private(set) var ended = 0
        func end() { ended += 1 }
    }

    @Test("A wait for a message, a held send, a sleeper or an append that never comes ends when cancelled")
    func waitsEndWhenCancelled() async {
        let recorder = StreamSendRecorder()
        let clock = ManualHeartbeatClock()
        let gate = GatedEventLog()
        let tally = Tally()
        let waits = [
            Task { await recorder.waitForCount(1); await tally.end() },
            Task { await recorder.waitUntilHeld(); await tally.end() },
            Task { await clock.waitForSleepers(1); await tally.end() },
            Task { await gate.waitUntilHeld(); await tally.end() }
        ]
        #expect(await EventStreamTestWire.eventually { await recorder.waiters.count == 2 })
        #expect(await EventStreamTestWire.eventually { await clock.waiters.count == 1 })
        #expect(await EventStreamTestWire.eventually { await gate.waiters.count == 1 })
        #expect(await tally.ended == 0)

        waits.forEach { $0.cancel() }
        #expect(await EventStreamTestWire.eventually { await tally.ended == waits.count })
        #expect(await recorder.waiters.isEmpty)
        #expect(await clock.waiters.isEmpty)
        #expect(await gate.waiters.isEmpty)
    }
}
#endif
