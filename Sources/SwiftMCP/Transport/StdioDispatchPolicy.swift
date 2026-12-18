#if Server
import Foundation

/// How a decoupled ``StdioTransport`` dispatches the requests it reads from stdin.
///
/// Stdin is always read and framed in order, one line at a time, whatever the
/// policy; the policy decides only whether the read loop waits for a request's
/// reply before it reads the next line.
public enum StdioDispatchPolicy: Sendable, Equatable {
    /// Each payload is fully handled before the next line is read (the default).
    ///
    /// A slow request holds every later request — and any
    /// `notifications/cancelled` for it — until it completes.
    case sequential

    /// Payloads are handled in order until the session is ready — `initialize`
    /// answered with a result, then `notifications/initialized` received; or,
    /// for a modern (`2026-07-28`) host that skips `initialize`, a
    /// `server/discover` or `_meta`-versioned modern request answered with a
    /// result — and from then on each payload carrying a request runs as its
    /// own tracked task while the loop goes on reading.
    ///
    /// Notifications (including `notifications/cancelled`) and the client's
    /// replies to server-initiated requests stay in order on the read loop, so a
    /// cancellation reaches its request without waiting behind it. Every reply is
    /// written to stdout as one whole line.
    ///
    /// When stdin reaches end-of-file, requests still in flight get up to
    /// `eofDrainTimeout` seconds to reply; whatever is left is then cancelled.
    /// ``StdioTransport/stop()`` cancels in-flight requests at once.
    case concurrentAfterInitialization(eofDrainTimeout: TimeInterval = 30)
}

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

/// Follows the session's opening as the read loop dispatches it in order, to
/// tell when concurrent dispatch may begin: the legacy `initialize` →
/// `notifications/initialized` handshake, or — for a modern (`2026-07-28`) host,
/// which may never send `initialize` — the first successful `server/discover`
/// or `_meta`-versioned modern request.
struct StdioHandshake {
    private var initializeSucceeded = false

    /// Whether the session finished its handshake.
    private(set) var isReady = false

    /// Records one in-order dispatched payload and the replies it produced.
    mutating func observe(_ messages: [JSONRPCMessage], replies: [JSONRPCMessage]) {
        let isModern = SessionInitializationGate.batchIsModern(messages)
        for message in messages {
            switch message {
            case .request(let request) where request.method == "initialize":
                initializeSucceeded = Self.succeeded(request.id, in: replies)
            case .request(let request) where request.method == "server/discover" || isModern:
                if Self.succeeded(request.id, in: replies) {
                    isReady = true
                }
            case .notification(let notification) where notification.method == "notifications/initialized":
                if initializeSucceeded {
                    isReady = true
                }
            default:
                break
            }
        }
    }

    /// Whether `replies` answer request `id` with a result rather than an error.
    private static func succeeded(_ id: JSONRPCID, in replies: [JSONRPCMessage]) -> Bool {
        replies.contains { reply in
            if case .response(let response) = reply {
                return response.id == id
            }
            return false
        }
    }

    /// Whether `messages` may run off the read loop: only once the session is
    /// ready, only when they carry a request (notifications and inbound replies
    /// keep their order), and never a renewed `initialize`.
    func dispatchesConcurrently(_ messages: [JSONRPCMessage]) -> Bool {
        guard isReady else { return false }
        var carriesRequest = false
        for case .request(let request) in messages {
            if request.method == "initialize" {
                return false
            }
            carriesRequest = true
        }
        return carriesRequest
    }
}
#endif
