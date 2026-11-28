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
    /// cancels it at once. `streamID` is the Streamable HTTP stream it writes to.
    internal func registerEventStream(id: JSONRPCID, streamID: UUID? = nil, cancel: @escaping @Sendable () -> Void) {
        if pendingCancellations.remove(id) != nil || disconnection.isMarked {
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

    /// Cancels every push stream of this session, as on teardown; with
    /// `streamID`, only those writing to that Streamable HTTP stream.
    internal func cancelEventStreams(onStream streamID: UUID? = nil) {
        for (id, stream) in eventStreams where streamID == nil || stream.streamID == streamID {
            eventStreams.removeValue(forKey: id)
            stream.cancel()
        }
    }
}
