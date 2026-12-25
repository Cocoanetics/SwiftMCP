#if Client
/// Runs the notification handlers of one HTTP stream in arrival order, apart from
/// the stream's read loop, so that a slow handler does not hold up the messages
/// behind it: the server's `ping`, or the response the handler itself waits for.
internal struct NotificationQueue: Sendable {
    private let continuation: AsyncStream<JSONRPCMessage.JSONRPCNotificationData>.Continuation
    private let task: Task<Void, Never>

    init(for proxy: MCPServerProxy) {
        let (notifications, continuation) = AsyncStream.makeStream(
            of: JSONRPCMessage.JSONRPCNotificationData.self
        )
        self.continuation = continuation
        self.task = Task { await Self.handle(notifications, on: proxy) }
    }

    /// Runs on the proxy's actor, where disconnecting cancels the queue: once that is done,
    /// no further handler starts.
    private static func handle(
        _ notifications: AsyncStream<JSONRPCMessage.JSONRPCNotificationData>,
        on proxy: isolated MCPServerProxy
    ) async {
        for await notification in notifications {
            // A cancelled `AsyncStream` still delivers what it has buffered.
            guard !Task.isCancelled else { return }
            await proxy.handleNotification(notification)
        }
    }

    func enqueue(_ notification: JSONRPCMessage.JSONRPCNotificationData) {
        continuation.yield(notification)
    }

    /// Ends the queue with its stream. Notifications already received are still handled.
    func finish() {
        continuation.finish()
    }

    /// Cancels the running handler and drops the notifications behind it.
    func cancel() {
        task.cancel()
    }

    /// Ends the queue and waits until every notification received was handled.
    /// Cancelling the caller cancels the queue.
    func drain() async {
        continuation.finish()
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }
}
#endif
