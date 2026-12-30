#if Server
import Foundation
import Testing
@testable import SwiftMCP

@Suite("Bounded webhook origin sessions", .tags(.unit))
struct WebhookOriginSessionPoolTests {
    private func origin(_ number: Int) throws -> WebhookOrigin {
        try WebhookOrigin(URL(string: "https://example.test:\(1000 + number)/hook")!)
    }

    @Test("Origin keys normalize case and default ports and exclude secrets")
    func origins() throws {
        let first = try WebhookOrigin(URL(string: "https://alice:secret@EXAMPLE.test/a?token=secret#fragment")!)
        let second = try WebhookOrigin(URL(string: "https://example.test:443/b")!)
        #expect(first == second)
        #expect(first != (try WebhookOrigin(URL(string: "http://example.test:443")!)))
        #expect(first != (try origin(1)))
        #expect(throws: URLError.self) { try WebhookOrigin(URL(string: "file:///tmp/test")!) }
    }

    @Test("Concurrent admission counts busy and retiring sessions in the 64-session cap")
    func pressure() async throws {
        let retired = HTTPTransportBox<[UUID]>([])
        let admitted = HTTPTransportBox<[UUID]>([])
        let pool = WebhookOriginSessionPool<UUID>(make: { $0 }, invalidate: { id in
            retired.modify { $0.append(id) }
        })
        let destination = try origin(0)
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<128 {
                group.addTask {
                    if let id = try? pool.acquire(for: destination) { admitted.modify { $0.append(id) } }
                }
            }
        }
        #expect(admitted.value.count == 64)
        #expect(pool.liveCount == 64)
        #expect(pool.inFlightCount == 64)
        #expect(retired.value.isEmpty)
        // A caller completing early (head, limit, timeout or cancellation) must
        // not release its lease. The router owns release after final callback.
        #expect(throws: URLError.self) { try pool.acquire(for: origin(1)) }
        let released = try #require(admitted.value.first)
        pool.release(released)
        #expect(throws: URLError.self) { try pool.acquire(for: origin(1)) }
        #expect(retired.value == [released])
        #expect(pool.liveCount == 64)
        pool.didInvalidate(released)
        #expect(pool.liveCount == 63)
        let replacement = try pool.acquire(for: origin(1))
        #expect(replacement != released)
        #expect(pool.liveCount == 64)
        // A duplicate or late acknowledgement cannot remove another session.
        pool.didInvalidate(released)
        #expect(pool.liveCount == 64)
    }

    @Test("Idle working set retires the oldest sessions and retains their slots until acknowledgement")
    func idleWorkingSet() throws {
        let retired = HTTPTransportBox<[UUID]>([])
        let pool = WebhookOriginSessionPool<UUID>(make: { $0 }, invalidate: { id in
            retired.modify { $0.append(id) }
        })
        var sessions: [UUID] = []
        for number in 0..<20 {
            let id = try pool.acquire(for: origin(number))
            sessions.append(id)
            pool.release(id)
        }
        #expect(retired.value == Array(sessions.prefix(4)))
        #expect(pool.liveCount == 20)
        #expect(pool.retirementCount == 0)
        #expect(pool.inFlightCount == 0)
        for id in retired.value { pool.didInvalidate(id) }
        #expect(pool.liveCount == 16)
        #expect(pool.retirementCount == 4)
        #expect(try pool.acquire(for: origin(19)) == sessions[19])
    }

    @Test("Serial sessions reuse only their bound origin; idle retirement never touches busy sessions")
    func isolationAndRetirement() throws {
        let retired = HTTPTransportBox<[UUID]>([])
        let pool = WebhookOriginSessionPool<UUID>(capacity: 2, make: { $0 }, invalidate: { id in
            retired.modify { $0.append(id) }
        })
        let first = try pool.acquire(for: origin(0))
        pool.release(first)
        #expect(try pool.acquire(for: origin(0)) == first)
        let second = try pool.acquire(for: origin(1))
        pool.release(second)
        #expect(throws: URLError.self) { try pool.acquire(for: origin(2)) }
        #expect(retired.value == [second])
        #expect(pool.inFlightCount == 1)
        #expect(throws: URLError.self) { try pool.acquire(for: origin(2)) }
        #expect(retired.value == [second])
        pool.didInvalidate(second)
        #expect(try pool.acquire(for: origin(2)) != second)
        #expect(pool.inFlightCount == 2)
    }
}
#endif
