//
//  UnixSocketLifecycle.swift
//  SwiftMCP
//
//  The state behind start, run and stop of `UnixSocketTransport`: its phase, what
//  it holds while it listens, and who waits for it to stop.
//

#if Server && !os(Windows)
import Foundation
import NIOCore
import NIOPosix
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(Android)
import Android
#endif

/// The transport's phase, and what it holds while listening. Lock-protected:
/// `deinit` reads it synchronously.
final class UnixSocketLifecycle: @unchecked Sendable {
    /// The socket file this transport created, by device and inode, so shutdown
    /// removes it only if nobody has replaced it since.
    struct SocketFile: Sendable {
        let device: UInt64
        let inode: UInt64

        init?(path: String) {
            var info = stat()
            guard lstat(path, &info) == 0 else { return nil }
            device = UInt64(truncatingIfNeeded: info.st_dev)
            inode = UInt64(truncatingIfNeeded: info.st_ino)
        }

        func unlinkIfCurrent(at path: String) {
            guard let current = SocketFile(path: path),
                  current.device == device, current.inode == inode else { return }
            _ = unlink(path)
        }
    }

    struct Listening: Sendable {
        let group: MultiThreadedEventLoopGroup
        let listener: Channel
        let file: SocketFile
    }

    private enum Phase {
        case stopped
        case starting(stopRequested: Bool)
        case running(Listening)
        case stopping(Task<Void, Never>)
    }

    private let lock = NSLock()
    private var phase: Phase = .stopped
    /// The start that the phase belongs to. Each one gets the next number, so that whatever
    /// belongs to an earlier start can tell that the transport has been started again.
    private var generation: UInt64 = 0
    /// Those who wait for this start to end.
    private var waiters: [CheckedContinuation<Void, Never>] = []

    /// Begins a new start when the transport is stopped, and joins the current one otherwise.
    /// Returns its generation in the same step: by the time of a later question, the transport
    /// could have been started again.
    func beginStarting() -> (generation: UInt64, isNew: Bool) {
        lock.withLock {
            guard case .stopped = phase else { return (generation, false) }
            generation += 1
            phase = .starting(stopRequested: false)
            return (generation, true)
        }
    }

    /// Records the listener, or starts its teardown if `stop()` was called meanwhile, and returns that.
    func finishStarting(
        _ listening: Listening, _ makeTeardown: (Listening) -> Task<Void, Never>
    ) -> Task<Void, Never>? {
        lock.withLock {
            guard case .starting(stopRequested: true) = phase else {
                phase = .running(listening)
                return nil
            }
            let teardown = makeTeardown(listening)
            phase = .stopping(teardown)
            return teardown
        }
    }

    /// Test seam: what the transport holds while it listens, `nil` at any other time.
    var listening: Listening? {
        lock.withLock { if case .running(let listening) = phase { listening } else { nil } }
    }

    func failStarting() {
        let resumed: [CheckedContinuation<Void, Never>] = lock.withLock {
            phase = .stopped
            defer { waiters.removeAll() }
            return waiters
        }
        resumed.forEach { $0.resume() }
    }

    /// The teardown to wait for: started now by `makeTeardown` when running, the
    /// one in progress when stopping, `nil` otherwise.
    ///
    /// - Parameter generation: The only start to stop. `nil` stops whichever is current.
    func stop(
        generation: UInt64? = nil, _ makeTeardown: (Listening) -> Task<Void, Never>
    ) -> Task<Void, Never>? {
        lock.withLock {
            if let generation, generation != self.generation { return nil }
            switch phase {
            case .running(let listening):
                let teardown = makeTeardown(listening)
                phase = .stopping(teardown)
                return teardown
            case .stopping(let teardown):
                return teardown
            case .starting:
                phase = .starting(stopRequested: true)
                return nil
            case .stopped:
                return nil
            }
        }
    }

    func finishStopping() {
        let resumed: [CheckedContinuation<Void, Never>] = lock.withLock {
            phase = .stopped
            defer { waiters.removeAll() }
            return waiters
        }
        resumed.forEach { $0.resume() }
    }

    /// Returns once the given start has ended, at once if a later one has begun.
    func waitUntilStopped(generation: UInt64) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let stopped: Bool = lock.withLock {
                if generation != self.generation { return true }
                if case .stopped = phase { return true }
                waiters.append(continuation)
                return false
            }
            if stopped { continuation.resume() }
        }
    }

    /// For a transport released while listening: close the listener, remove the
    /// socket file, and let the event loop go, without waiting.
    func abandon(path: String) {
        let listening: Listening? = lock.withLock {
            guard case .running(let listening) = phase else { return nil }
            phase = .stopped
            return listening
        }
        guard let listening else { return }
        listening.listener.close(promise: nil)
        listening.file.unlinkIfCurrent(at: path)
        listening.group.shutdownGracefully { _ in }
    }

    /// A flag claimed once, from any thread.
    final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var claimed = false

        func claim() -> Bool {
            lock.withLock {
                guard !claimed else { return false }
                claimed = true
                return true
            }
        }
    }
}
#endif
