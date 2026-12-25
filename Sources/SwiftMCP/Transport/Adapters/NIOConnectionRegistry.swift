//
//  NIOConnectionRegistry.swift
//  SwiftMCP
//
//  The accepted-connection and handler-task bookkeeping behind
//  `NIOHTTPServerAdapter.shutdown()`; with `NIOHTTPServerAdapter.swift`,
//  `NIOHTTPChannelHandler.swift` and `NIOSSEConnection.swift` the only
//  server-side code linking swift-nio.
//

#if Server
import Foundation
import Logging
@preconcurrency import NIOConcurrencyHelpers
@preconcurrency import NIOCore

/// The connections the listener accepted and the handler tasks serving them,
/// so the adapter's shutdown can quiesce both before its event loops go down.
///
/// Closing the listener first (#217) keeps *new* connections off a dying loop.
/// The *accepted* ones still touch their loop from off it for as long as they
/// live — an SSE write awaited from a handler task, the post-response check,
/// an engine-side `terminate()` — and each such touch after
/// `shutdownGracefully` closed the loop is NIO's "Cannot schedule tasks on an
/// EventLoop that has already shut down". `quiesce(slowHandlerWarningAfter:)`
/// refuses new off-loop schedules, waits for any already in ``withChannel(_:_:)``,
/// then closes every channel and awaits its handler tasks while the loops are
/// still up, so no touch is left to land on a closed one.
///
/// Lock-protected rather than an actor: registration runs on an event loop,
/// inside the synchronous child-channel initializer.
final class NIOConnectionRegistry: @unchecked Sendable {
    private let logger: Logger
    private let lock = NIOLock()
    private var channels: [ObjectIdentifier: Channel] = [:]
    private struct HandlerTask {
        let channelID: ObjectIdentifier
        let task: Task<Void, Never>
    }
    private var tasks: [UUID: HandlerTask] = [:]
    private var isQuiescing = false
    /// Off-loop event-loop scheduling calls currently in progress. Quiesce
    /// waits until this reaches zero before closing channels and, later, the
    /// adapter shuts the loops down.
    private var activeLoopCalls = 0
    private var loopCallsDrainedWaiters: [CheckedContinuation<Void, Never>] = []

    init(logger: Logger) {
        self.logger = logger
    }

    /// Includes cancelled tasks until their operation has actually returned.
    var taskCount: Int { lock.withLock { tasks.count } }
    var connectionCount: Int { lock.withLock { channels.count } }
    /// True while `quiesce` is blocked on a ``withChannel(_:_:)`` call that
    /// started before the quiesce. The shutdown-race test waits on this
    /// instead of a timeout.
    var isWaitingForInFlightLoopCalls: Bool {
        lock.withLock { isQuiescing && !loopCallsDrainedWaiters.isEmpty }
    }

    /// Accepted sockets grouped by remote host, without the port. A channel
    /// whose address is not known yet counts as unnamed.
    func connectionPeers() -> (named: [String: Int], unnamed: Int) {
        lock.withLock {
            var named: [String: Int] = [:]
            var unnamed = 0
            for channel in channels.values {
                if let peer = channel.remoteAddress?.ipAddress {
                    named[peer, default: 0] += 1
                } else {
                    unnamed += 1
                }
            }
            return (named, unnamed)
        }
    }

    /// Track `channel` until it closes. `false` once the quiesce has begun:
    /// the caller closes the channel instead of serving it.
    func register(_ channel: Channel) -> Bool {
        let id = ObjectIdentifier(channel)
        let accepted = lock.withLock { () -> Bool in
            guard !isQuiescing else { return false }
            channels[id] = channel
            return true
        }
        guard accepted else { return false }
        channel.closeFuture.whenComplete { [weak self] _ in
            guard let self else { return }
            let tasks = lock.withLock {
                channels.removeValue(forKey: id)
                return self.tasks.values.filter { $0.channelID == id }.map(\.task)
            }
            // Cancellation handlers may run synchronously and re-enter the
            // registry. Keep cancellation outside the bookkeeping lock.
            for task in tasks { task.cancel() }
        }
        return true
    }

    /// Run `operation` until its channel closes. Keep the task tracked through
    /// cancellation cleanup so shutdown still joins it before stopping the loops.
    /// Refused after the channel closes or the whole-server quiesce begins.
    func spawn(on channel: Channel, _ operation: @escaping @Sendable () async -> Void) {
        lock.withLock {
            let channelID = ObjectIdentifier(channel)
            guard !isQuiescing, channels[channelID] != nil, channel.isActive else { return }
            let id = UUID()
            // Created while holding the lock so the task is registered before
            // its self-removal can run.
            let task = Task { [weak self] in
                await operation()
                guard let self else { return }
                lock.withLock { _ = tasks.removeValue(forKey: id) }
            }
            tasks[id] = HandlerTask(channelID: channelID, task: task)
        }
    }

    /// Runs `body` with `channel` while preventing quiesce from finishing until
    /// `body` returns. Returns `nil` when the channel is gone or quiesce has
    /// begun, so a later `terminate()` or `endResponse()` does nothing.
    ///
    /// `body` must be synchronous and only schedule NIO work: it holds the
    /// shutdown pin until it returns.
    func withChannel<T>(_ channel: Channel, _ body: (Channel) -> T) -> T? {
        let accepted = lock.withLock { () -> Bool in
            guard !isQuiescing, channels[ObjectIdentifier(channel)] != nil else { return false }
            activeLoopCalls += 1
            return true
        }
        guard accepted else { return nil }
        defer { finishLoopCall() }
        return body(channel)
    }

    /// Close every tracked connection, then cancel its handler tasks and wait
    /// for every one of them to finish.
    ///
    /// Cancellation ends quiet custom streams, which have no engine-owned
    /// registration to reconcile. MCP replay state is retained separately by
    /// the engine. Whatever a cancelled task still writes fails on the closed
    /// channel, whose loop is still up.
    ///
    /// The wait has no deadline. A task released early would still be able to
    /// touch its channel once it resumes — attach to its close future, write
    /// its stream's end — and that is exactly the scheduling onto a shut-down
    /// loop this registry exists to prevent; the loops stay up until the last
    /// task is done. A handler that ignores cancellation therefore holds the
    /// shutdown for as long as it runs, which is logged after
    /// `slowHandlerWarningAfter` so a hung stop can be traced to it.
    func quiesce(slowHandlerWarningAfter warningDelay: TimeInterval) async {
        let (channels, tasks) = lock.withLock { () -> ([Channel], [Task<Void, Never>]) in
            isQuiescing = true
            return (Array(self.channels.values), self.tasks.values.map(\.task))
        }
        await waitForInFlightLoopCalls()
        for channel in channels {
            channel.close(promise: nil)
        }
        for channel in channels {
            try? await channel.closeFuture.get()
        }
        for task in tasks {
            task.cancel()
        }
        let watchdog = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(warningDelay * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            let remaining = lock.withLock { self.tasks.count }
            if remaining > 0 {
                let message = "Shutdown is waiting for \(remaining) request handler(s) still running "
                    + "\(warningDelay)s after cancellation; the event loops stay up until they finish"
                logger.warning("\(message)")
            }
        }
        for task in tasks {
            await task.value
        }
        watchdog.cancel()
    }

    /// Waits until every ``withChannel(_:_:)`` call that started before quiesce
    /// has finished scheduling onto the event loop.
    private func waitForInFlightLoopCalls() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let drained: Bool = lock.withLock {
                if activeLoopCalls == 0 { return true }
                loopCallsDrainedWaiters.append(continuation)
                return false
            }
            if drained { continuation.resume() }
        }
    }

    private func finishLoopCall() {
        let waiters: [CheckedContinuation<Void, Never>] = lock.withLock {
            activeLoopCalls -= 1
            guard isQuiescing, activeLoopCalls == 0 else { return [] }
            defer { loopCallsDrainedWaiters.removeAll() }
            return loopCallsDrainedWaiters
        }
        waiters.forEach { $0.resume() }
    }
}
#endif
