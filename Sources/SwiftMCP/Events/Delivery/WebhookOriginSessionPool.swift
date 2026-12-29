#if Server
import Foundation

/// The scheme, normalized host and effective port only. Never retains credentials,
/// paths, query strings, subscription identifiers or signing material.
internal struct WebhookOrigin: Hashable, Sendable {
    let scheme: String
    let host: String
    let port: Int

    init(_ url: URL) throws {
        guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.host?.lowercased(), !host.isEmpty else { throw URLError(.badURL) }
        self.scheme = scheme
        self.host = host
        port = url.port ?? (scheme == "https" ? 443 : 80)
    }
}

/// A monotonic deadline supported by all deployment targets, including iOS 15.
/// Keep admission and response collection on the same budget without wall-clock
/// adjustments or the newer Clock API's deployment requirements.
internal struct WebhookAdmissionDeadline: Sendable {
    private let expiration: UInt64

    init(timeout: TimeInterval) {
        let seconds = timeout.isNaN ? 0 : max(0, min(timeout, 31_536_000))
        let now = DispatchTime.now().uptimeNanoseconds
        let (end, overflow) = now.addingReportingOverflow(UInt64(seconds * 1_000_000_000))
        expiration = overflow ? UInt64.max : end
    }

    var remainingNanoseconds: UInt64 {
        let now = DispatchTime.now().uptimeNanoseconds
        return expiration > now ? expiration - now : 0
    }

    var hasExpired: Bool { remainingNanoseconds == 0 }
}

/// One request per resource; retiring resources still consume capacity. Callers
/// release only after the task's last callback has returned, and acknowledge
/// retirement only after the invalidation callback has returned.
internal final class WebhookOriginSessionPool<Resource: Sendable>: @unchecked Sendable {
    private struct Entry {
        let origin: WebhookOrigin
        let resource: Resource
        var busy = true
        var retiring = false
        var idleOrder: UInt64 = 0
    }

    private let lock = NSLock()
    private let capacity: Int
    private let make: @Sendable (UUID) -> Resource
    private let invalidate: @Sendable (Resource) -> Void
    private var entries: [UUID: Entry] = [:]
    private var retiredCount = 0
    private final class Waiter: @unchecked Sendable {
        let id = UUID()
        let origin: WebhookOrigin
        let deadline: WebhookAdmissionDeadline
        var continuation: CheckedContinuation<Resource, Error>?
        var cancelled = false
        var finished = false
        var retiring = false
        var timer: Task<Void, Never>?

        init(origin: WebhookOrigin, deadline: WebhookAdmissionDeadline) {
            self.origin = origin
            self.deadline = deadline
        }
    }
    private var waiters: [Waiter] = []
    private var idleOrder: UInt64 = 0

    init(capacity: Int = 64, make: @escaping @Sendable (UUID) -> Resource,
         invalidate: @escaping @Sendable (Resource) -> Void) {
        precondition(capacity > 0)
        self.capacity = capacity
        self.make = make
        self.invalidate = invalidate
    }

    /// Reserve capacity in arrival order before any request is prepared or sent.
    func acquire(for origin: WebhookOrigin, before deadline: WebhookAdmissionDeadline) async throws -> Resource {
        let waiter = Waiter(origin: origin, deadline: deadline)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.withLock {
                    waiter.continuation = continuation
                    waiters.append(waiter)
                    waiter.timer = Task {
                        do { try await Task.sleep(nanoseconds: deadline.remainingNanoseconds) } catch { return }
                        self.cancel(waiter, error: MCPWebhookAdmissionError.capacityUnavailable)
                    }
                }
                pump()
            }
        } onCancel: {
            self.cancel(waiter, error: CancellationError())
        }
    }

    private func cancel(_ waiter: Waiter, error: Error) {
        let continuation = lock.withLock { () -> CheckedContinuation<Resource, Error>? in
            guard !waiter.finished else { return nil }
            waiter.cancelled = true
            guard let continuation = waiter.continuation else { return nil }
            waiter.finished = true
            waiter.timer?.cancel()
            waiters.removeAll { $0.id == waiter.id }
            return continuation
        }
        continuation?.resume(throwing: error)
        pump()
    }

    private func pump() {
        var completions: [(CheckedContinuation<Resource, Error>, Result<Resource, Error>)] = []
        var retirements: [Resource] = []
        lock.withLock {
            while let waiter = waiters.first {
                guard let continuation = waiter.continuation else { break }
                let result: Result<Resource, Error>
                if waiter.cancelled {
                    result = .failure(CancellationError())
                } else if waiter.deadline.hasExpired {
                    result = .failure(MCPWebhookAdmissionError.capacityUnavailable)
                } else if let resource = takeAvailable(for: waiter.origin) {
                    result = .success(resource)
                } else {
                    // Reserve the retiring slot for the head waiter. New arrivals
                    // cannot reuse it or evict more sessions while it closes.
                    if !waiter.retiring, let id = oldestIdleID {
                        entries[id]?.retiring = true
                        waiter.retiring = true
                        if let resource = entries[id]?.resource { retirements.append(resource) }
                    }
                    break
                }
                waiters.removeFirst()
                waiter.finished = true
                waiter.timer?.cancel()
                completions.append((continuation, result))
            }
        }
        for resource in retirements { invalidate(resource) }
        for (continuation, result) in completions { continuation.resume(with: result) }
    }

    /// Called only with the lock held. Allocation and reuse cannot bypass FIFO.
    private func takeAvailable(for origin: WebhookOrigin) -> Resource? {
        if let id = entries.first(where: { $0.value.origin == origin && !$0.value.busy && !$0.value.retiring })?.key {
            entries[id]?.busy = true
            return entries[id]?.resource
        }
        guard entries.count < capacity else { return nil }
        let id = UUID()
        let resource = make(id)
        entries[id] = Entry(origin: origin, resource: resource)
        return resource
    }

    func acquire(for origin: WebhookOrigin) throws -> Resource {
        let (resource, retired): (Resource?, Resource?) = lock.withLock {
            guard waiters.isEmpty else { return (nil, nil) }
            if let resource = takeAvailable(for: origin) { return (resource, nil) }
            if let id = oldestIdleID {
                entries[id]!.retiring = true
                return (nil, entries[id]!.resource)
            }
            return (nil, nil)
        }
        if let retired { invalidate(retired) }
        guard let resource else {
            // No URL or secrets in the error. No POST has been created or sent.
            throw URLError(.resourceUnavailable)
        }
        return resource
    }

    func release(_ id: UUID) {
        let retired: Resource? = lock.withLock {
            guard entries[id]?.busy == true else { return nil }
            entries[id]?.busy = false
            idleOrder &+= 1
            entries[id]?.idleOrder = idleOrder
            // Keep a small idle working set, leaving headroom for concurrent
            // deliveries. Retirement is driven by completions, without timers.
            if waiters.isEmpty, entries.values.filter({ !$0.busy && !$0.retiring }).count > min(16, capacity / 2),
               let oldest = oldestIdleID {
                entries[oldest]?.retiring = true
                return entries[oldest]?.resource
            }
            return nil
        }
        if let retired { invalidate(retired) }
        pump()
    }

    /// Access only while holding `lock`. Keep recently used origins available.
    private var oldestIdleID: UUID? {
        entries.filter { !$0.value.busy && !$0.value.retiring }
            .min { $0.value.idleOrder < $1.value.idleOrder }?.key
    }

    func didInvalidate(_ id: UUID) {
        lock.withLock {
            guard entries[id]?.retiring == true else { return }
            entries.removeValue(forKey: id)
            retiredCount += 1
        }
        pump()
    }

    var admissionWaiterCount: Int { lock.withLock { waiters.count } }
    var retirementCount: Int { lock.withLock { retiredCount } }
    var liveCount: Int { lock.withLock { entries.count } }
    var inFlightCount: Int { lock.withLock { entries.values.filter(\.busy).count } }
}
#endif
