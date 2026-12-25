import Foundation

extension Session {
    /// Record session activity and clear any pending expiry.
    public func touchActivity() {
        lastActivityAt = Date()
        expiresAt = nil
    }

    /// Record that the client sent a message (or a batch) on this session.
    internal func recordReceivedMessage() {
        receivedMessageCount += 1
        touchActivity()
    }

    /// Pings the client. Returns whether it is alive: it answered, or sent any other
    /// message after the ping, before `timeout` passed.
    internal func respondsToPing(timeout: TimeInterval) async -> Bool {
        let receivedBefore = receivedMessageCount
        let id = JSONRPCID.string(UUID().uuidString)
        // Runs on this actor, so not before `send` has registered the ping.
        let deadline = Task {
            try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            _ = self.responses.fail(id, with: CancellationError())
        }
        defer { deadline.cancel() }
        do {
            try await send(.request(id: id, method: "ping", params: nil))
            return true
        } catch {
            return receivedMessageCount != receivedBefore
        }
    }
}
