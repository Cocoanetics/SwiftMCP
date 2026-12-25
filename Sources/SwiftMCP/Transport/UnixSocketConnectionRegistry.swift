//
//  UnixSocketConnectionRegistry.swift
//  SwiftMCP
//
//  Accepted connections and the off-loop tasks touching their channels, so
//  `UnixSocketTransport.stop()` finishes every channel close, open task, and
//  in-flight scheduling call before shutting the event loop down.
//

#if Server && !os(Windows)
import Foundation
import NIOCore

/// The open connections, by session ID, plus the closing connections and
/// off-loop work that shutdown must finish before taking the event loop down.
///
/// Lock-protected rather than an actor because registration runs synchronously
/// in the child-channel initializer, on the event loop.
final class UnixSocketConnectionRegistry: @unchecked Sendable {
    struct Entry {
        let channel: Channel
        let tasks: ConnectionTaskTracker
        var credentials: PeerCredentials?
        /// True once teardown has claimed this connection. The entry stays in
        /// `entries` until `channel.closeFuture` completes so shutdown still
        /// waits for its channel, while open-connection queries treat it as gone.
        var isClosing = false
    }

    struct ShutdownSnapshot {
        let channels: [Channel]
        let trackers: [ConnectionTaskTracker]
        let openTasks: [Task<Void, Never>]
        let cancelledHandlers: [Task<Void, Never>]
    }

    /// Handle for a connection claimed by ``beginClosing(id:)``. Keeps the
    /// event loop from shutting down until ``closeChannel()`` finishes
    /// scheduling the close (or `deinit` releases the pin if dropped early).
    final class ClosingConnection: @unchecked Sendable {
        let channel: Channel
        let tasks: ConnectionTaskTracker
        private let registry: UnixSocketConnectionRegistry
        private let lock = NSLock()
        private var finished = false

        fileprivate init(
            registry: UnixSocketConnectionRegistry,
            channel: Channel,
            tasks: ConnectionTaskTracker
        ) {
            self.registry = registry
            self.channel = channel
            self.tasks = tasks
        }

        deinit {
            if claimFinish() {
                registry.finishLoopCall()
            }
        }

        /// Schedules `channel.close(promise: nil)` on the still-live event loop
        /// and releases the shutdown pin. Idempotent.
        func closeChannel() {
            guard claimFinish() else { return }
            channel.close(promise: nil)
            registry.finishLoopCall()
        }

        private func claimFinish() -> Bool {
            lock.withLock {
                guard !finished else { return false }
                finished = true
                return true
            }
        }
    }

    private let lock = NSLock()
    private var entries: [UUID: Entry] = [:]
    /// In-flight `open(_:)` tasks, awaited by shutdown before the loop stops.
    private var openTasks: [UUID: Task<Void, Never>] = [:]
    /// Handlers already cancelled by per-connection teardown, still running.
    private var drainingHandlers: [UUID: Task<Void, Never>] = [:]
    /// Off-loop event-loop scheduling calls currently in progress. Shutdown
    /// waits until this reaches zero before taking the event loop down.
    private var activeLoopCalls = 0
    private var loopCallsDrainedWaiters: [CheckedContinuation<Void, Never>] = []
    private var isClosed = false

    /// Open connections right now, excluding connections already closing.
    var count: Int {
        lock.withLock {
            entries.values.reduce(0) { $0 + ($1.isClosing ? 0 : 1) }
        }
    }

    /// Accepts connections again, for a transport that is (re)starting.
    func open() {
        lock.withLock { isClosed = false }
    }

    /// Tracks a new connection until its channel's `closeFuture` completes.
    /// `false` once the transport is shutting down: the caller closes the
    /// channel instead of serving it.
    ///
    /// If the channel closes before either ``beginClosing(id:)`` or
    /// ``beginShutdown()`` claims it, `onUnclaimedClose` runs outside the lock
    /// with the removed entry so its handlers are cancelled and its session
    /// removed without scheduling another `channel.close`.
    func register(
        id: UUID,
        channel: Channel,
        tasks: ConnectionTaskTracker,
        onUnclaimedClose: @escaping @Sendable (Entry) -> Void
    ) -> Bool {
        let accepted: Bool = lock.withLock {
            guard !isClosed else { return false }
            entries[id] = Entry(channel: channel, tasks: tasks, credentials: nil)
            return true
        }
        guard accepted else { return false }
        channel.closeFuture.whenComplete { [weak self] _ in
            guard let self else { return }
            let unclaimed: Entry? = self.lock.withLock {
                guard let entry = self.entries.removeValue(forKey: id) else { return nil }
                return entry.isClosing ? nil : entry
            }
            if let unclaimed {
                onUnclaimedClose(unclaimed)
            }
        }
        return true
    }

    /// Whether `id` is registered and still open (not closing or shutting down).
    func isOpen(id: UUID) -> Bool {
        lock.withLock {
            guard !isClosed, let entry = entries[id] else { return false }
            return !entry.isClosing
        }
    }

    /// Records the connection's credentials. `false` when it is closing or gone.
    func setCredentials(_ credentials: PeerCredentials, for id: UUID) -> Bool {
        lock.withLock {
            guard !isClosed, let entry = entries[id], !entry.isClosing else { return false }
            entries[id]?.credentials = credentials
            return true
        }
    }

    func channel(for id: UUID) -> Channel? {
        lock.withLock {
            guard !isClosed, let entry = entries[id], !entry.isClosing else { return nil }
            return entry.channel
        }
    }

    /// Runs `body` with the open channel for `id` while preventing the event
    /// loop from shutting down until `body` returns. Returns `nil` when the
    /// connection is closing/gone or the registry has closed for shutdown.
    ///
    /// `body` must be synchronous and non-reentrant (only scheduling NIO work
    /// and attaching completion callbacks, never calling back into this registry).
    func withChannel<T>(for id: UUID, _ body: (Channel) -> T) -> T? {
        let channel: Channel? = lock.withLock {
            guard !isClosed, let entry = entries[id], !entry.isClosing else { return nil }
            activeLoopCalls += 1
            return entry.channel
        }
        guard let channel else { return nil }
        defer { finishLoopCall() }
        return body(channel)
    }

    /// Starts the connection's `open(_:)` task and tracks it until it returns
    /// so shutdown waits for it before shutting the event loop down. Refused
    /// once the connection is closing or shutdown has begun.
    func spawnOpen(for id: UUID, _ operation: @escaping @Sendable () async -> Void) {
        lock.withLock {
            guard !isClosed, let entry = entries[id], !entry.isClosing else { return }
            // Created while holding the lock so the task is registered before
            // its self-removal can run.
            openTasks[id] = Task { [weak self] in
                await operation()
                self?.finishOpen(id: id)
            }
        }
    }

    /// Claims an open connection for per-connection teardown.
    ///
    /// The entry stays registered (marked closing) until its channel's
    /// `closeFuture` completes, and the event loop is pinned open until the
    /// returned ``ClosingConnection/closeChannel()`` runs. A second call for
    /// the same `id`, or a call after ``beginShutdown()``, returns `nil`.
    func beginClosing(id: UUID) -> ClosingConnection? {
        lock.withLock {
            guard !isClosed, let entry = entries[id], !entry.isClosing else { return nil }
            entries[id]?.isClosing = true
            activeLoopCalls += 1
            return ClosingConnection(registry: self, channel: entry.channel, tasks: entry.tasks)
        }
    }

    /// Retains cancelled request-handler tasks until they finish so shutdown
    /// still waits for them (within its handler timeout) even when their
    /// connection was torn down before `stop()` ran.
    func trackCancelledHandlers(_ tasks: [Task<Void, Never>]) {
        guard !tasks.isEmpty else { return }
        let ids: [UUID] = lock.withLock {
            tasks.map { task in
                let token = UUID()
                drainingHandlers[token] = task
                return token
            }
        }
        Task { [weak self] in
            for task in tasks { await task.value }
            self?.removeDrainingHandlers(ids)
        }
    }

    /// Refuses new connections and off-loop channel uses, marks every remaining
    /// entry closing so `closeFuture` callbacks do not duplicate teardown, and
    /// hands back every channel (including already-closing ones whose
    /// `closeFuture` has not completed yet), task tracker, open task, and
    /// cancelled handler for shutdown to finish before the event loop stops.
    func beginShutdown() -> ShutdownSnapshot {
        lock.withLock {
            isClosed = true
            var channels: [Channel] = []
            var trackers: [ConnectionTaskTracker] = []
            for id in entries.keys {
                entries[id]?.isClosing = true
                if let entry = entries[id] {
                    channels.append(entry.channel)
                    trackers.append(entry.tasks)
                }
            }
            return ShutdownSnapshot(
                channels: channels,
                trackers: trackers,
                openTasks: Array(openTasks.values),
                cancelledHandlers: Array(drainingHandlers.values)
            )
        }
    }

    /// Waits until every off-loop scheduling call (including any in-flight
    /// ``ClosingConnection/closeChannel()``) started before ``beginShutdown()``
    /// has finished scheduling onto the event loop.
    func waitForInFlightLoopCalls() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let drained: Bool = lock.withLock {
                if activeLoopCalls == 0 { return true }
                loopCallsDrainedWaiters.append(continuation)
                return false
            }
            if drained { continuation.resume() }
        }
    }

    /// Each open connection with its credentials, `nil` while still being opened.
    func snapshot() -> [(id: UUID, credentials: PeerCredentials?)] {
        lock.withLock {
            entries.compactMap { id, entry in
                entry.isClosing ? nil : (id, entry.credentials)
            }
        }
    }

    private func finishOpen(id: UUID) {
        lock.withLock { _ = openTasks.removeValue(forKey: id) }
    }

    private func removeDrainingHandlers(_ ids: [UUID]) {
        lock.withLock {
            for id in ids { drainingHandlers.removeValue(forKey: id) }
        }
    }

    fileprivate func finishLoopCall() {
        let waiters: [CheckedContinuation<Void, Never>] = lock.withLock {
            activeLoopCalls -= 1
            guard isClosed, activeLoopCalls == 0 else { return [] }
            defer { loopCallsDrainedWaiters.removeAll() }
            return loopCallsDrainedWaiters
        }
        waiters.forEach { $0.resume() }
    }
}
#endif
