import Foundation

/// A live `events/stream` push stream on a session.
struct EventStreamRegistration: Sendable {
    let streamID: UUID?
    let cancel: @Sendable () -> Void
}

extension Session {
    /// Registers the task of a live `events/stream` push stream under its request
    /// id, so `notifications/cancelled` reaches it after its request's dispatch
    /// returned. A cancellation that already arrived, or a disconnected client,
    /// cancels it at once, as does a Streamable HTTP stream `streamID` (the one it
    /// writes to) whose client already disconnected.
    internal func registerEventStream(id: JSONRPCID, streamID: UUID? = nil, cancel: @escaping @Sendable () -> Void) {
        let streamClosed = streamID.map { closedRequestStreams.contains($0) } ?? false
        if pendingCancellations.remove(id) != nil || disconnection.isMarked || streamClosed {
            cancel()
            return
        }
        eventStreams[id] = EventStreamRegistration(streamID: streamID, cancel: cancel)
    }

    /// Drops the registration of a stream that ended.
    internal func unregisterEventStream(id: JSONRPCID) {
        eventStreams.removeValue(forKey: id)
        pendingCancellations.remove(id)
    }

    /// Whether a push stream is registered under `id`.
    internal func hasEventStream(id: JSONRPCID) -> Bool {
        eventStreams[id] != nil
    }

    /// The client of the Streamable HTTP request stream `streamID` disconnected:
    /// its push streams are cancelled, and so is one that registers on it later
    /// (its handler may not have reached the registration yet).
    internal func requestStreamDisconnected(_ streamID: UUID) {
        // Bounded like `pendingCancellations`; push streams run on modern
        // per-request sessions, which see one request stream each.
        if closedRequestStreams.count < 128 {
            closedRequestStreams.insert(streamID)
        }
        cancelEventStreams(onStream: streamID)
    }

    /// Cancels every push stream of this session, as on teardown; with
    /// `streamID`, only those writing to that Streamable HTTP stream.
    internal func cancelEventStreams(onStream streamID: UUID? = nil) {
        for (id, stream) in eventStreams where streamID == nil || stream.streamID == streamID {
            eventStreams.removeValue(forKey: id)
            stream.cancel()
        }
    }
}
