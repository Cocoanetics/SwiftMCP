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
    private var waitingCount = 0
    private var idleOrder: UInt64 = 0

    init(capacity: Int = 64, make: @escaping @Sendable (UUID) -> Resource,
         invalidate: @escaping @Sendable (Resource) -> Void) {
        precondition(capacity > 0)
        self.capacity = capacity
        self.make = make
        self.invalidate = invalidate
    }

    /// Admission only: no URLSession task or POST exists while waiting. A
    /// bounded sleep avoids retaining continuations or starting background work;
    /// both cancellation and the caller's original deadline end the wait.
    func acquire(for origin: WebhookOrigin, before deadline: WebhookAdmissionDeadline) async throws -> Resource {
        var waiting = false
        defer {
            if waiting { lock.withLock { waitingCount -= 1 } }
        }
        while true {
            try Task.checkCancellation()
            guard !deadline.hasExpired else { throw URLError(.timedOut) }
            do {
                return try acquire(for: origin)
            } catch let error as URLError where error.code == .resourceUnavailable {
                if !waiting {
                    lock.withLock { waitingCount += 1 }
                    waiting = true
                }
                try await Task.sleep(nanoseconds: min(5_000_000, deadline.remainingNanoseconds))
            }
        }
    }

    func acquire(for origin: WebhookOrigin) throws -> Resource {
        let (resource, retired): (Resource?, Resource?) = lock.withLock {
            let reusable = entries.first { $0.value.origin == origin && !$0.value.busy && !$0.value.retiring }
            if let id = reusable?.key {
                entries[id]!.busy = true
                return (entries[id]!.resource, nil)
            }
            if entries.count < capacity {
                let id = UUID()
                let resource = make(id)
                entries[id] = Entry(origin: origin, resource: resource)
                return (resource, nil)
            }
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
            if entries.values.filter({ !$0.busy && !$0.retiring }).count > min(16, capacity / 2),
               let oldest = oldestIdleID {
                entries[oldest]?.retiring = true
                return entries[oldest]?.resource
            }
            return nil
        }
        if let retired { invalidate(retired) }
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
    }

    var admissionWaiterCount: Int { lock.withLock { waitingCount } }
    var retirementCount: Int { lock.withLock { retiredCount } }
    var liveCount: Int { lock.withLock { entries.count } }
    var inFlightCount: Int { lock.withLock { entries.values.filter(\.busy).count } }
}
#endif
