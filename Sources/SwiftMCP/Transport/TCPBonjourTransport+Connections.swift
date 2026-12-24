#if Server
import Foundation
import Logging

#if canImport(Network)
import Network

extension TCPBonjourTransport {
    // MARK: - Connections

    internal func handleNewConnection(_ connection: NWConnection) {
        let connectionID = UUID()
        let tracker = ConnectionTaskTracker()
        let output = ConnectionOutput(stallTimeout: sendStallTimeout, queue: queue) { [weak self] in
            guard let self else { return }
            self.logger.warning("TCP client stopped reading (\(connectionID.abbreviated)); closing its connection")
            Task { await self.cleanupConnection(id: connectionID) }
        }

        // Installed before the first suspension: a connection that fails while
        // its session is still being created must already have a cleanup path.
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.logger.info("TCP connection ready: \(connectionID.abbreviated)")
            case .failed(let error):
                self.logger.error("TCP connection failed (\(connectionID.abbreviated)): \(error)")
                Task {
                    await self.cleanupConnection(id: connectionID)
                    await self.escalateIfDescriptorExhaustion(error)
                }
            case .cancelled:
                Task {
                    await self.cleanupConnection(id: connectionID)
                }
            default:
                break
            }
        }

        Task {
            // One session per TCP connection; `SessionManager` attaches this
            // transport so outbound bytes route back over the same socket.
            let session = await sessionManager.session(id: connectionID)

            guard await state.addConnection(
                id: connectionID, connection: connection, tasks: tracker, output: output
            ) else {
                // The transport stopped while this connection was being set up.
                // Every early return on this path must cancel: the kernel already
                // allocated the descriptor at accept, and only `cancel()` frees it.
                connection.cancel()
                await sessionManager.removeSession(id: connectionID)
                return
            }
            connection.start(queue: queue)
            startReceiveLoop(
                TCPConnectionEntry(connection: connection, tasks: tracker, output: output),
                session: session, connectionID: connectionID
            )
        }
    }

    internal func cleanupConnection(id: UUID) async {
        // `removeConnection` cancels the `NWConnection` (releasing its socket)
        // and every in-flight dispatch task for this connection.
        await state.removeConnection(id: id)
        await sessionManager.removeSession(id: id)
    }

    internal func startReceiveLoop(_ entry: TCPConnectionEntry, session: Session, connectionID: UUID) {
        receiveNext(entry, session: session, connectionID: connectionID, framer: LineFramer())
    }

    internal func receiveNext(
        _ entry: TCPConnectionEntry,
        session: Session,
        connectionID: UUID,
        framer: LineFramer
    ) {
        let (connection, tracker, output) = (entry.connection, entry.tasks, entry.output)
        connection.receive(
            minimumIncompleteLength: 1,
            maximumLength: 64 * 1024
        ) { [weak self] data, _, isComplete, error in
            guard let self else { return }

            // Line assembly happens synchronously on the connection's serial
            // queue: receive callbacks arrive in order here, whereas hopping
            // each chunk into a task would let two chunks interleave mid-line.
            // Only the dispatch of complete lines leaves the queue.
            var lines: [String] = []
            if let data, !data.isEmpty {
                output.noteProgress()
                framer.append(data)
                lines = framer.extractLines()
            }

            if let error {
                self.logger.error("TCP receive error (\(connectionID.abbreviated)): \(error)")
                self.dispatchLines(lines, session: session, tracker: tracker)
                Task {
                    await self.cleanupConnection(id: connectionID)
                }
                return
            }

            if isComplete {
                // All appends happened on this queue, so the final unterminated
                // line is complete here — flushing from a racing task could run
                // before the data callback and silently drop it.
                if let remaining = framer.remainder() {
                    lines.append(remaining)
                }
                // The final lines dispatch tracked like every other batch — a
                // one-shot client delivers request and FIN in the same read,
                // and an untracked handler here would be unreapable: a hung
                // tool would block cleanup forever with nothing able to cancel
                // it. The drain below bounds it exactly like earlier handlers.
                self.dispatchLines(lines, session: session, tracker: tracker)
                // A clean EOF is a half-close, not an abort: the peer may keep
                // its read side open for replies still being computed. Let the
                // tracked handlers drain (bounded) before the socket is torn
                // down; cleanup's cancel reaps whatever outlived the timeout.
                // Untracked on purpose: this task waits on the tracked ones,
                // so tracking it would have it wait on itself.
                let drainTimeout = self.eofDrainTimeout
                Task {
                    await tracker.drain(timeout: drainTimeout)
                    await self.cleanupConnection(id: connectionID)
                }
                return
            }

            self.dispatchLines(lines, session: session, tracker: tracker)
            self.receiveNext(entry, session: session, connectionID: connectionID, framer: framer)
        }
    }

    /// Dispatches already-extracted lines on a task tracked by the connection,
    /// so teardown can cancel whatever they started.
    ///
    /// Cancellation notifications go first: coalesced into the same read as
    /// the request they name (one client flush, Nagle, a single 64 KB read),
    /// they would otherwise wait in this sequential loop behind that request's
    /// completion and cancel nothing. Handled first, the session retains them
    /// until the request registers and cancels it on the spot.
    private func dispatchLines(_ lines: [String], session: Session, tracker: ConnectionTaskTracker) {
        guard !lines.isEmpty else { return }
        tracker.spawn {
            let (cancellations, rest) = Self.partitionCancellations(lines)
            for line in cancellations {
                await self.handleLine(line, session: session)
            }
            for line in rest {
                await self.handleLine(line, session: session)
            }
        }
    }

    /// Splits out `notifications/cancelled` lines; see
    /// ``LineDispatch/partitionCancellations(_:)``.
    internal static func partitionCancellations(
        _ lines: [String]
    ) -> (cancellations: [String], rest: [String]) {
        LineDispatch.partitionCancellations(lines)
    }

    /// Escalates descriptor exhaustion to a terminal transport failure.
    ///
    /// Out of descriptors, this process cannot accept anything anymore — and the
    /// listener itself reports nothing in that state (it stays `.ready` and
    /// silently stops accepting), so the failure must be caught wherever it does
    /// surface. Failing terminally makes `run()` throw, so a supervised daemon
    /// exits and gets restarted instead of serving nothing forever.
    internal func escalateIfDescriptorExhaustion(_ error: NWError) async {
        guard Self.isDescriptorExhaustion(error) else { return }
        logger.critical("Out of file descriptors (\(error)); failing the TCP+Bonjour transport terminally.")
        await state.failTerminally(TransportError.resourceExhausted(
            "The process is out of file descriptors; the TCP+Bonjour transport cannot accept connections."
        ))
    }

    /// `true` for POSIX `EMFILE` (per-process) / `ENFILE` (system-wide)
    /// descriptor-table exhaustion.
    internal static func isDescriptorExhaustion(_ error: NWError) -> Bool {
        if case .posix(let code) = error, code == .EMFILE || code == .ENFILE {
            return true
        }
        return false
    }

    /// Decodes one newline-delimited line and routes it. The session is bound as
    /// `Session.current` for the duration, so a tool's outbound (responses,
    /// notifications, mid-call `sampling`/`elicitation` requests) flows back over
    /// this connection.
    internal func handleLine(_ line: String, session: Session) async {
        let route = LineDispatch.Route(
            dispatcher: dispatcher, server: server, logger: logger, label: "TCP",
            reply: { [weak self] replies in try await self?.send(replies) }
        )
        await LineDispatch.handle(line, session: session, route: route)
    }
}
#endif
#endif
