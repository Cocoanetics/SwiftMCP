#if Server
import Foundation
import Testing
@testable import SwiftMCP

@Suite("Webhook session admission", .tags(.unit), .timeLimit(.minutes(1)))
struct WebhookAdmissionTests {
    private var origin: WebhookOrigin { get throws { try WebhookOrigin(URL(string: "https://example.test")!) } }

    @Test("The first foreign origin owns the slot it retires before a busy origin can reuse it")
    func fifoAcrossOrigins() async throws {
        let retired = HTTPTransportBox<[UUID]>([])
        let pool = WebhookOriginSessionPool<UUID>(capacity: 2, make: { $0 }, invalidate: { id in
            retired.modify { $0.append(id) }
        })
        let originA = try origin
        let originB = try WebhookOrigin(URL(string: "https://other.test")!)
        let first = try pool.acquire(for: originA)
        _ = try pool.acquire(for: originA)
        let waiting = Task { try await pool.acquire(for: originB, before: .init(timeout: 5)) }
        #expect(await HTTPTransportTestHelpers.waitForCondition { pool.admissionWaiterCount == 1 })
        pool.release(first)
        #expect(retired.value == [first])
        #expect(throws: URLError.self) { try pool.acquire(for: originA) }
        pool.didInvalidate(first)
        let admitted = try await waiting.value
        #expect(admitted != first)
        #expect(pool.inFlightCount == 2)
        #expect(throws: URLError.self) { try pool.acquire(for: originA) }
    }

    @Test("Deadline conversion handles all timeout inputs without overflow",
          arguments: [TimeInterval.nan, -.infinity, -1, 0, 0.5, .infinity, .greatestFiniteMagnitude])
    func deadlineConversion(timeout: TimeInterval) {
        let deadline = WebhookAdmissionDeadline(timeout: timeout)
        #expect(deadline.remainingNanoseconds <= 31_536_000_000_000_000)
        if !(timeout > 0) {
            #expect(deadline.hasExpired)
        } else {
            #expect(deadline.remainingNanoseconds > 0)
        }
    }

    @Test("Busy admission waits for callback release without allocating another session")
    func busyAdmission() async throws {
        let pool = WebhookOriginSessionPool<UUID>(capacity: 2, make: { $0 }, invalidate: { _ in })
        let destination = try origin
        let first = try pool.acquire(for: destination)
        _ = try pool.acquire(for: destination)
        let waiting = Task { try await pool.acquire(for: destination, before: .init(timeout: 5)) }
        #expect(await HTTPTransportTestHelpers.waitForCondition { pool.admissionWaiterCount == 1 })
        #expect(pool.liveCount == 2)
        pool.release(first)
        #expect(try await waiting.value == first)
        #expect(pool.liveCount == 2)
        #expect(pool.admissionWaiterCount == 0)
    }

    @Test("Retiring admission holds capacity until invalidation acknowledgement")
    func retiringAdmission() async throws {
        let pool = WebhookOriginSessionPool<UUID>(capacity: 1, make: { $0 }, invalidate: { _ in })
        let destination = try origin
        let first = try pool.acquire(for: destination)
        pool.release(first) // capacity one retains no idle sessions
        let waiting = Task { try await pool.acquire(for: destination, before: .init(timeout: 5)) }
        #expect(await HTTPTransportTestHelpers.waitForCondition { pool.admissionWaiterCount == 1 })
        #expect(pool.liveCount == 1)
        #expect(pool.inFlightCount == 0)
        pool.didInvalidate(first)
        #expect(try await waiting.value != first)
        #expect(pool.liveCount == 1)
        #expect(pool.admissionWaiterCount == 0)
    }

    @Test("Saturated admission respects cancellation and the original deadline", arguments: [false, true])
    func cancellationAndDeadline(retiring: Bool) async throws {
        let pool = WebhookOriginSessionPool<UUID>(capacity: 1, make: { $0 }, invalidate: { _ in })
        let destination = try origin
        let first = try pool.acquire(for: destination)
        if retiring { pool.release(first) }
        let waiting = Task { try await pool.acquire(for: destination, before: .init(timeout: 5)) }
        #expect(await HTTPTransportTestHelpers.waitForCondition { pool.admissionWaiterCount == 1 })
        waiting.cancel()
        await #expect(throws: CancellationError.self) { try await waiting.value }
        #expect(pool.admissionWaiterCount == 0)
        let deadline = WebhookAdmissionDeadline(timeout: 0.05)
        let error = await #expect(throws: MCPWebhookAdmissionError.self) {
            try await pool.acquire(for: destination, before: deadline)
        }
        #expect(error == .capacityUnavailable)
        #expect(deadline.hasExpired)
        #expect(pool.liveCount == 1)
        #expect(pool.admissionWaiterCount == 0)
        // Expired admission must never allocate, even if a slot is now free.
        pool.release(first)
        pool.didInvalidate(first)
        let expired = await #expect(throws: MCPWebhookAdmissionError.self) {
            try await pool.acquire(for: destination, before: deadline)
        }
        #expect(expired == .capacityUnavailable)
        #expect(pool.liveCount == 0)
    }
}
#endif
