//
//  NIOHTTPServerAdapter.swift
//  SwiftMCP
//
//  The swift-nio adapter behind the ``MCPHTTPEngine`` seam: the listening socket,
//  the HTTP/1 pipeline, and the shutdown that quiesces accepted connections
//  before the event loops go down. With `NIOHTTPChannelHandler.swift` (the
//  per-connection read/write loops), `NIOConnectionRegistry.swift` and
//  `NIOSSEConnection.swift` (the `Channel` liveness/close wiring) these are the
//  *only* files in the HTTP/SSE server linking the swift-nio server stack — the
//  engine (`HTTPSSETransport`, routing, sessions, SSE) is NIO-free. Swapping in
//  Network.framework means siblings of these files, not changes to the engine.
//

#if Server
import Foundation
import Logging
@preconcurrency import NIOConcurrencyHelpers
@preconcurrency import NIOCore
import NIOFoundationCompat
import NIOHTTP1
import NIOHTTPTypes
import NIOHTTPTypesHTTP1
import NIOPosix
import HTTPTypes

/// Owns the listening socket and event-loop group, and drives inbound requests
/// into the ``MCPHTTPEngine``.
final class NIOHTTPServerAdapter: @unchecked Sendable {
    private let engine: any MCPHTTPEngine
    private let logger: Logger
    private let group: EventLoopGroup
    private var channel: Channel?
    /// The listeners on the engine's `additionalHosts`, closed with `channel`.
    private var additionalChannels: [Channel] = []
    /// Completes once the listener has closed; see `start()` for why it is not
    /// the listener's `closeFuture` itself. A task, not the stream it drains:
    /// awaiting a task's value neither ends on the awaiter's cancellation nor
    /// limits the number of awaiters, while iterating a stream does both.
    private var listenerClosed: Task<Void, Never>?
    /// The accepted connections and their handler tasks, quiesced by `shutdown()`.
    private let connections: NIOConnectionRegistry
    var connectionCount: Int { connections.connectionCount }
    func connectionPeers() -> (named: [String: Int], unnamed: Int) { connections.connectionPeers() }
    /// True while `shutdown()` is waiting for an SSE `terminate()` or
    /// `endResponse()` that began before quiesce.
    var isWaitingForInFlightLoopCalls: Bool { connections.isWaitingForInFlightLoopCalls }
    /// The shutdown in progress once `shutdown()` ran; `waitUntilClosed()` joins it.
    private var shutdownTask: Task<Void, Error>?
    private let lock = NIOLock()

    /// How long `shutdown()` waits for cancelled handler tasks before it logs
    /// that they are holding it. It keeps waiting: the loops outlive every task.
    static let slowHandlerWarningDelay: TimeInterval = 5

    /// How many ports a start on port `0` tries before it fails because an
    /// additional host's address is taken. macOS hands ephemeral ports out in
    /// sequence, so the tries have to get past a few taken neighbors.
    static let ephemeralPortAttempts = 10

    init(engine: any MCPHTTPEngine, logger: Logger) {
        // Re-assert SIG_IGN without blocking this thread. Event-loop threads
        // inherit a SIGPIPE block only while they are created, then this
        // thread's mask is restored. Their writev returns EPIPE even if
        // libcurl's sigpipe_restore later puts SIG_DFL back. NIO cannot pass
        // MSG_NOSIGNAL to writev.
        POSIXSignalShield.ignoreSIGPIPE()
        self.engine = engine
        self.logger = logger
        self.connections = NIOConnectionRegistry(logger: logger)
        self.group = POSIXSignalShield.withSIGPIPEBlockedForNewThreads {
            MultiThreadedEventLoopGroup(numberOfThreads: System.coreCount)
        }
    }

    /// Bind the listener and return the actually-bound port (resolving an
    /// ephemeral `0`). The caller (engine) records it as its public `port`.
    /// `primaryHostBound` is an internal seam for deterministic tests: it gets
    /// each port the primary host was bound on, before the additional hosts are.
    func start(primaryHostBound: (@Sendable (_ port: Int) -> Void)? = nil) async throws -> Int {
        let engine = self.engine
        let logger = self.logger
        let connections = self.connections
        var bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.backlog, value: 256)
            .childChannelInitializer { channel in
                Self.keepSocketFromChildProcesses(channel)
                // The listener's close completes on its own loop while a
                // connection it accepted just before may still be queued for
                // setup on another; the registry refuses it once the shutdown
                // has begun, so nothing serves a connection the quiesce missed.
                guard connections.register(channel) else {
                    return channel.close()
                }
                return Self.configurePipeline(of: channel, engine: engine, logger: logger, connections: connections)
            }
            .childChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(ChannelOptions.socketOption(.so_keepalive), value: 1)
            .childChannelOption(ChannelOptions.maxMessagesPerRead, value: 16)
            .childChannelOption(ChannelOptions.allowRemoteHalfClosure, value: true)

        bootstrap = Self.withKeepAlive(bootstrap)
        #if !os(Windows)
        // So a restarted server can bind its port while connections of the
        // last one are still in TIME_WAIT. Winsock's SO_REUSEADDR means
        // something else: it lets listeners share an address, so a second
        // server would bind a port in use instead of failing, and another
        // process could bind an address an additional host holds. An
        // additional host doesn't need it to bind beside a wildcard host:
        // with no option set, Winsock allows that within one user account
        // (`WinsockListenerSharingTests`). It would not if the wildcard
        // listener had SO_EXCLUSIVEADDRUSE.
        bootstrap = bootstrap.serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
        #endif

        do {
            let (channel, boundPort) = try await bindListeners(with: bootstrap, primaryHostBound: primaryHostBound)
            logger.info("Server started and listening on \(engine.configuredHost):\(boundPort)")
            for host in engine.additionalHosts {
                logger.info("Server also listening on \(host):\(boundPort)")
            }

            // Attached now, while the listener's loop is up: attaching to a
            // future from off its loop schedules onto that loop, which
            // `waitUntilClosed()` must not do — `shutdown()` may have taken
            // the loop down by the time `run()` gets there.
            let (listenerClosed, closedContinuation) = AsyncStream<Void>.makeStream()
            self.listenerClosed = Task { for await _ in listenerClosed {} }
            channel.closeFuture.whenComplete { [logger] result in
                switch result {
                case .success:
                    logger.info("Server channel closed normally")
                case .failure(let error):
                    logger.error("Server channel closed with error: \(error)")
                }
                closedContinuation.finish()
            }
            return boundPort
        } catch {
            // The group was created in `init`; a failed bind is the only path
            // on which nobody will ever call `shutdown()`, and each leaked
            // group is `System.coreCount` threads plus a kqueue descriptor.
            try? await shutdown()
            switch error {
            case let ioError as IOError:
                throw bindingError(for: ioError, host: engine.configuredHost, port: engine.configuredPort)
            case let failure as AdditionalHostFailure:
                throw bindingError(for: failure.error, host: failure.host, port: failure.port)
            default:
                logger.error("Server error: \(error)")
                throw TransportError.bindingFailed(error.localizedDescription)
            }
        }
    }

    /// Binds the primary host and, on the same port, the additional ones.
    ///
    /// For port `0` the kernel picks a port that is free for the primary host,
    /// and an additional host's address can still be taken on it: `SO_REUSEADDR`
    /// lets a wildcard listener bind beside a socket that has the port on one
    /// address, such as another server listening on `127.0.0.1` alone. The caller
    /// asked for any free port, so the start then moves to a new one. An explicit
    /// port fails at once.
    private func bindListeners(
        with bootstrap: ServerBootstrap,
        primaryHostBound: (@Sendable (_ port: Int) -> Void)?
    ) async throws -> (channel: Channel, port: Int) {
        var attemptsLeft = engine.configuredPort == 0 ? Self.ephemeralPortAttempts : 1
        while true {
            attemptsLeft -= 1
            let channel = try await Self.bindListener(
                with: bootstrap, host: engine.configuredHost, port: engine.configuredPort
            )
            self.channel = channel
            let port = channel.localAddress?.port ?? engine.configuredPort
            primaryHostBound?(port)
            do {
                try await bindAdditionalHosts(with: bootstrap, port: port)
                return (channel, port)
            } catch let failure as AdditionalHostFailure
                where BindFailure(failure.error) == .addressInUse && attemptsLeft > 0 {
                logger.info("Port \(port) is already in use on \(failure.host); trying another port")
                await closeListeners()
            }
        }
    }

    /// Binds the engine's `additionalHosts` on the primary listener's port, so
    /// each is held by this server rather than left for another process to
    /// bind more specifically than the primary host.
    private func bindAdditionalHosts(with bootstrap: ServerBootstrap, port: Int) async throws {
        for host in engine.additionalHosts {
            do {
                additionalChannels.append(try await Self.bindListener(with: bootstrap, host: host, port: port))
            } catch let ioError as IOError {
                throw AdditionalHostFailure(host: host, port: port, error: ioError)
            }
        }
    }

    /// The additional host that could not be bound, and why.
    private struct AdditionalHostFailure: Error {
        let host: String
        let port: Int
        let error: IOError
    }

    /// Closes every listener; returns once their port is free again.
    private func closeListeners() async {
        for listener in additionalChannels {
            listener.close(promise: nil)
            try? await listener.closeFuture.get()
        }
        additionalChannels = []
        channel?.close(promise: nil)
        try? await channel?.closeFuture.get()
    }

    private static func configurePipeline(
        of channel: Channel,
        engine: any MCPHTTPEngine,
        logger: Logger,
        connections: NIOConnectionRegistry
    ) -> EventLoopFuture<Void> {
        // Below the pipeline handler, whose swallowed reads would hide
        // a streaming response's peer closure on Darwin.
        channel.pipeline.addHandler(StreamingPeerClosureHandler()).flatMap {
            channel.pipeline.configureHTTPServerPipeline()
        }.flatMap {
            channel.pipeline.addHandler(HTTPLogger(redactedHeaders: { engine.redactedLogHeaders }))
        }.flatMap {
            // Above the logger, so that the log shows the header this one sets.
            channel.pipeline.addHandler(ConnectionCloseHandler())
        }.flatMap {
            // Translate NIO's HTTP/1 request/response parts to and from
            // swift-http-types so the channel handler works in
            // HTTPRequest / HTTPResponse / HTTPFields directly.
            channel.pipeline.addHandler(HTTP1ToHTTPServerCodec(secure: false))
        }.flatMap {
            channel.pipeline.addHandler(
                NIOHTTPChannelHandler(engine: engine, logger: logger, connections: connections)
            )
        }
    }

    /// Suspends until the listener has closed and, when `shutdown()` closed it,
    /// until the event-loop group is down too, so `run()` outlives the loops.
    /// Cancelling the caller does not end the wait: `run()` returning early
    /// would leave the listener bound and the loops running with nothing left
    /// to stop them.
    func waitUntilClosed() async throws {
        if let listenerClosed {
            await listenerClosed.value
        }
        if let shutdown = lock.withLock({ shutdownTask }) {
            try await shutdown.value
        }
    }

    /// Close the listener first, then the connections it accepted, and only then
    /// shut the event-loop group down. The group closes its loops concurrently:
    /// a connection the still-open listener accepted onto an already-closed loop
    /// was registered via `flatSubmit`, whose promise then leaked — fatal in
    /// debug builds — and a task scheduled onto a closed loop from a connection
    /// that outlived it (an SSE write, its post-response check, an engine-side
    /// `terminate()`) is NIO's "Cannot schedule tasks on an EventLoop that has
    /// already shut down", announced to become a forced crash. So every accepted
    /// channel is closed and its handler tasks are done before a loop goes down —
    /// all of them, however long a handler takes to honor its cancellation.
    /// Repeated calls join the first.
    func shutdown() async throws {
        let shutdown = lock.withLock { () -> Task<Void, Error> in
            if let shutdownTask { return shutdownTask }
            let task = Task { [self] in
                await closeListeners()
                await settleInFlightAccepts()
                await connections.quiesce(slowHandlerWarningAfter: Self.slowHandlerWarningDelay)
                try await shutDownGroup()
            }
            shutdownTask = task
            return task
        }
        try await shutdown.value
    }

    /// Lets the connections accepted just before the listener closed finish
    /// NIO's own accept sequence while every loop is still up.
    ///
    /// For each accepted connection NIO submits the pipeline setup to the
    /// child's loop and hops back to the listener's loop; finding the listener
    /// closed, it closes the child from there — a hop onto the child's loop
    /// again. Each hop schedules onto the other loop, and the group shutdown
    /// closes its loops concurrently, so a hop that runs late lands on a loop
    /// already gone (seen as four warnings at once: one per churning client).
    /// Two passes of an empty task over every loop let both hops land first:
    /// the first pass runs every pending setup, the second every hop-back, and
    /// the close the hop-back schedules goes onto a loop that is still up.
    private func settleInFlightAccepts() async {
        for _ in 0..<2 {
            for loop in group.makeIterator() {
                try? await loop.submit {}.get()
            }
        }
    }

    private func shutDownGroup() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            group.shutdownGracefully { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    private func bindingError(for error: IOError, host: String, port: Int) -> TransportError {
        let errorMessage: String
        switch BindFailure(error) {
        case .addressInUse:
            errorMessage = "Port \(port) is already in use on \(host). "
                + "Please choose a different port or ensure no other service is using this port."
        case .noPermission:
            errorMessage = "Permission denied to bind to port \(port). This port may require elevated privileges."
        case .addressNotAvailable:
            errorMessage = "The address \(host) is not available for binding."
        case .other:
            errorMessage = "Failed to bind to \(host):\(port). Error: \(error.localizedDescription)"
        }
        logger.error("\(errorMessage)")
        return TransportError.bindingFailed(errorMessage)
    }
}
#endif
