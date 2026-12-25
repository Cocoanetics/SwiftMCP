#if Server
import Foundation

extension HTTPSSETransport {
    /// Defines the available keep-alive modes for maintaining connections.
    public enum KeepAliveMode: Sendable {
        case none
        case sse
        case ping
    }

    /// Start the keep-alive timer that sends messages every 60 seconds.
    internal func startKeepAliveTimer() {
        // A resumed DispatchSourceTimer must be cancelled, not just overwritten.
        stopKeepAliveTimer()
        keepAliveTimer = DispatchSource.makeTimerSource(queue: DispatchQueue.global())
        keepAliveTimer?.schedule(deadline: .now(), repeating: .seconds(60))
        keepAliveTimer?.setEventHandler { [weak self] in
            self?.sendKeepAlive()
        }
        keepAliveTimer?.resume()
        logger.trace("Started keep-alive timer")
    }

    /// Stop the keep-alive timer.
    internal func stopKeepAliveTimer() {
        keepAliveTimer?.cancel()
        keepAliveTimer = nil
        logger.trace("Stopped keep-alive timer")
    }

    /// Send a keep-alive message to all connected SSE clients.
    internal func sendKeepAlive() {
        Task { [weak self] in
            guard let self = self else { return }

            switch self.keepAliveMode {
            case .none:
                return
            case .sse:
                let activeStreamIDs = await self.sessionManager.activeStreamIDs()
                for streamID in activeStreamIDs {
                    _ = await self.sessionManager.sendComment("keep-alive", to: streamID)
                }
            case .ping:
                // Listen streams are never a session's primary general stream, so the
                // pings below don't reach them; comment them so idle proxies keep them open.
                await self.sessionManager.sendListenKeepAlive()
                await self.sessionManager.forEachSession { session in
                    guard await self.sessionManager.hasActivePrimaryGeneralConnection(for: session.id) else {
                        return
                    }

                    Task { await self.sessionManager.checkKeepAlive(session, timeout: 30) }
                }
            }
        }
    }
}

extension SessionManager {
    /// Pings the session and ends it when its client gave no sign of life in time.
    func checkKeepAlive(
        _ session: Session,
        timeout: TimeInterval,
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = {
            try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000))
        }
    ) async {
        if await !session.respondsToPing(timeout: timeout, sleep: sleep) {
            await disconnectSession(session)
        }
    }
}
#endif
