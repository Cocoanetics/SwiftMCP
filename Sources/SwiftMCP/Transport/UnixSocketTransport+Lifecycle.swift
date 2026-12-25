//
//  UnixSocketTransport+Lifecycle.swift
//  SwiftMCP
//
//  Start, run, stop and send: the socket file's creation and removal, the event
//  loop, and the ordered shutdown that closes connections before the loop goes.
//

#if Server && !os(Windows)
import Foundation
import Logging
import NIOCore
import NIOPosix
import ServiceLifecycle
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(Android)
import Android
#endif

extension UnixSocketTransport {
    // MARK: - Lifecycle

    /// Creates the socket file and starts accepting connections. Returns once the
    /// socket listens; a second call while running does nothing.
    ///
    /// - Throws: ``UnixSocketError/pathTooLong(path:length:limit:)``,
    ///   ``UnixSocketError/addressInUse(path:)`` when another server listens on the
    ///   path, ``UnixSocketError/notASocket(path:)`` when a file that is not a
    ///   socket is there, or ``UnixSocketError/operationFailed(operation:path:errno:)``.
    public func start() async throws {
        guard lifecycle.beginStarting() else { return }
        let listening: UnixSocketLifecycle.Listening
        do {
            listening = try await listen()
        } catch {
            lifecycle.failStarting()
            throw error
        }
        listening.listener.closeFuture.whenComplete { [weak self] _ in
            // The listener only closes on its own when it fails; stop cleanly then.
            self?.requestStop()
        }
        logger.info("Listening on Unix socket \(path)")
        // There is a teardown to wait for when `stop()` was called while starting.
        await lifecycle.finishStarting(listening, startTeardown)?.value
    }

    /// Starts the transport and returns once it has stopped: through ``stop()``,
    /// a graceful shutdown of its `ServiceGroup`, or cancellation.
    public func run() async throws {
        try await start()
        await withGracefulShutdownHandler {
            await withTaskCancellationHandler {
                await lifecycle.waitUntilStopped()
            } onCancel: {
                self.requestStop()
            }
        } onGracefulShutdown: { [weak self] in
            self?.requestStop()
        }
    }

    /// Stops accepting, closes every connection — cancelling its in-flight
    /// requests — removes the socket file and shuts the event loop down.
    /// Idempotent; a concurrent call waits for the first.
    public func stop() async throws {
        await requestStop()?.value
    }

    /// Begins to stop, unless that has begun already, and returns the teardown to wait for.
    /// Whatever stops the transport from inside calls this right away: from a task of its own,
    /// the call could come after the next `start()`, and would stop the transport again.
    @discardableResult
    private func requestStop() -> Task<Void, Never>? {
        lifecycle.stop(startTeardown)
    }

    private func startTeardown(of listening: UnixSocketLifecycle.Listening) -> Task<Void, Never> {
        Task { await self.tearDown(listening) }
    }

    // MARK: - Disconnect

    /// Closes the session's connection and cancels its in-flight requests, as when
    /// the client goes.
    public func disconnect(_ session: Session) async {
        await cleanupConnection(id: session.id)
    }

    // MARK: - Send

    public func send(_ data: Data) async throws {
        guard let session = Session.current else {
            throw TransportError.bindingFailed("No active session for send")
        }
        guard let channel = connections.channel(for: session.id) else {
            throw TransportError.bindingFailed("No Unix socket connection for session \(session.id.abbreviated)")
        }
        logger.trace("Unix socket OUT:\n\n\((String(bytes: data, encoding: .utf8) ?? "").redactedMessage)")
        var buffer = channel.allocator.buffer(capacity: data.count + 1)
        buffer.writeBytes(data)
        buffer.writeInteger(UInt8(ascii: "\n"))
        try await channel.writeAndFlush(buffer)
    }

    // MARK: - Listening

    private func listen() async throws -> UnixSocketLifecycle.Listening {
        try UnixSocket.validate(path: path)
        try removeStaleSocket()
        let (descriptor, file) = try bindSocket()

        POSIXSignalShield.ignoreSIGPIPE()
        let group = POSIXSignalShield.withSIGPIPEBlockedForNewThreads {
            MultiThreadedEventLoopGroup(numberOfThreads: 1)
        }
        connections.open()
        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.backlog, value: 128)
            // Off until the session exists; `open(_:)` turns it on.
            .childChannelOption(ChannelOptions.autoRead, value: false)
            .childChannelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
            .childChannelInitializer { [weak self] channel in
                guard let self else { return channel.close() }
                return self.initializeChannel(channel)
            }
        do {
            // The socket is bound, with its mode and group, but not listening:
            // NIO calls `listen()` here, so no client could connect before.
            let listener = try await bootstrap.withBoundSocket(descriptor).get()
            return UnixSocketLifecycle.Listening(group: group, listener: listener, file: file)
        } catch {
            file.unlinkIfCurrent(at: path)
            try? await group.shutdownGracefully()
            let code = (error as? IOError)?.errnoCode ?? EIO
            throw UnixSocketError.operationFailed(operation: "listen()", path: path, errno: code)
        }
    }

    /// Removes a socket file nobody listens on; refuses a live socket or a file
    /// that is not a socket.
    private func removeStaleSocket() throws {
        switch try UnixSocket.occupant(of: path) {
        case .none:
            return
        case .listeningSocket:
            throw UnixSocketError.addressInUse(path: path)
        case .notASocket:
            throw UnixSocketError.notASocket(path: path)
        case .staleSocket:
            logger.notice("Removing stale Unix socket \(path): nothing is listening on it")
            guard unlink(path) == 0 || errno == ENOENT else {
                throw UnixSocketError.operationFailed(operation: "unlink()", path: path, errno: errno)
            }
        }
    }

    /// A socket bound to the path, its file given the mode and group — not yet
    /// listening, so nobody can connect while the file still has the mode the
    /// umask gave it.
    private func bindSocket() throws -> (Int32, UnixSocketLifecycle.SocketFile) {
        let descriptor = try UnixSocket.makeStreamSocket(path: path)
        do {
            let bound = try UnixSocket.withAddress(path: path) { address, length in
                bind(descriptor, address, length) == 0 ? 0 : errno
            }
            guard bound == 0 else {
                if bound == EADDRINUSE { throw UnixSocketError.addressInUse(path: path) }
                throw UnixSocketError.operationFailed(operation: "bind()", path: path, errno: bound)
            }
            do {
                return (descriptor, try configureSocketFile())
            } catch {
                _ = unlink(path)
                throw error
            }
        } catch {
            _ = close(descriptor)
            throw error
        }
    }

    private func configureSocketFile() throws -> UnixSocketLifecycle.SocketFile {
        guard chmod(path, mode_t(mode)) == 0 else {
            throw UnixSocketError.operationFailed(operation: "chmod()", path: path, errno: errno)
        }
        // `uid_t.max` is `(uid_t)-1`: leave the owner as it is.
        if let groupID, chown(path, uid_t.max, gid_t(groupID)) != 0 {
            throw UnixSocketError.operationFailed(operation: "chown()", path: path, errno: errno)
        }
        guard let file = UnixSocketLifecycle.SocketFile(path: path) else {
            throw UnixSocketError.operationFailed(operation: "lstat()", path: path, errno: errno)
        }
        return file
    }

    // MARK: - Shutdown

    /// Listener first, then the connections it accepted and their handlers, then
    /// the socket file, and the event loop last: nothing may schedule onto a loop
    /// that is gone.
    private func tearDown(_ listening: UnixSocketLifecycle.Listening) async {
        listening.listener.close(promise: nil)
        try? await listening.listener.closeFuture.get()
        // Accepts already under way finish their setup and hop-back on the loop,
        // as `NIOHTTPServerAdapter.settleInFlightAccepts()` explains.
        for _ in 0..<2 {
            try? await listening.group.any().submit {}.get()
        }

        let open = connections.closeAll()
        var handlers: [Task<Void, Never>] = []
        for entry in open.values {
            handlers += entry.tasks.cancelAllReturningTasks()
            entry.channel.close(promise: nil)
        }
        for entry in open.values {
            try? await entry.channel.closeFuture.get()
        }
        if !(await Self.waitForHandlers(handlers, timeout: 5)) {
            logger.warning("Unix socket request handlers ignored cancellation for 5 s; shutting down anyway")
        }
        await sessionManager.removeAllSessions()

        listening.file.unlinkIfCurrent(at: path)
        try? await listening.group.shutdownGracefully()
        logger.info("Stopped listening on Unix socket \(path)")
        lifecycle.finishStopping()
    }

    /// Whether every handler finished before the timeout.
    private static func waitForHandlers(_ handlers: [Task<Void, Never>], timeout: TimeInterval) async -> Bool {
        guard !handlers.isEmpty else { return true }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let once = UnixSocketLifecycle.Once()
            Task {
                for handler in handlers { await handler.value }
                if once.claim() { continuation.resume(returning: true) }
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                if once.claim() { continuation.resume(returning: false) }
            }
        }
    }
}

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
    private var waiters: [CheckedContinuation<Void, Never>] = []

    /// `true` when the transport was stopped and is now starting.
    func beginStarting() -> Bool {
        lock.withLock {
            guard case .stopped = phase else { return false }
            phase = .starting(stopRequested: false)
            return true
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
    func stop(_ makeTeardown: (Listening) -> Task<Void, Never>) -> Task<Void, Never>? {
        lock.withLock {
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

    /// Returns once the transport is stopped.
    func waitUntilStopped() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let stopped: Bool = lock.withLock {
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
