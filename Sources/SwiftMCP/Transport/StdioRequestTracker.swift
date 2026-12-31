#if Server || Client
import Foundation

/// Tracks the requests a concurrent ``StdioTransport`` has in flight, so EOF
/// and `stop()` can drain or cancel them instead of leaking them.
///
/// Unlike ``ConnectionTaskTracker``, cancelling keeps the tasks registered until
/// they actually finish, so the transport can wait (bounded) for them to settle.
final class StdioRequestTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var closed = false
    private var session: Session?

    /// Admits requests again, as a read loop starts serving `session`.
    func open(session: Session) {
        lock.withLock {
            closed = false
            self.session = session
        }
    }

    /// Forgets the session once its read loop ended, so it is not retained.
    func detachSession() {
        lock.withLock { session = nil }
    }

    /// Spawns `operation` as a tracked task that removes itself when it
    /// finishes. Returns `false`, running nothing, once the tracker is closed.
    @discardableResult
    func spawn(_ operation: @escaping @Sendable () async -> Void) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return false }
        let id = UUID()
        // Registered under the lock, so the task's self-removal cannot run first.
        tasks[id] = Task { [weak self] in
            await operation()
            self?.remove(id)
        }
        return true
    }

    /// Refuses new requests from now on, returning the session they ran in.
    /// Closing and admission share the lock, so nothing is admitted after this.
    func closeAdmission() -> Session? {
        lock.withLock {
            closed = true
            return session
        }
    }

    /// Cancels every tracked task; each stays tracked until it returns.
    func cancelAll() {
        let pending = lock.withLock { Array(tasks.values) }
        for task in pending {
            task.cancel()
        }
    }

    var isClosed: Bool {
        lock.withLock { closed }
    }

    var count: Int {
        lock.withLock { tasks.count }
    }

    /// Waits until every tracked task has finished, or the deadline passes.
    /// Returns `true` when nothing is left in flight.
    @discardableResult
    func drain(timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while count > 0, Date() < deadline {
            do {
                try await Task.sleep(nanoseconds: 10_000_000)
            } catch {
                // Cancelled: stop waiting rather than spin on a sleep that no
                // longer suspends.
                break
            }
        }
        return count == 0
    }

    private func remove(_ id: UUID) {
        lock.withLock { _ = tasks.removeValue(forKey: id) }
    }
}

#endif
