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
        self.task = Task {
            for await notification in notifications {
                await proxy.handleNotification(notification)
            }
        }
    }

    func enqueue(_ notification: JSONRPCMessage.JSONRPCNotificationData) {
        continuation.yield(notification)
    }

    /// Ends the queue with its stream. Notifications already received are still
    /// handled, unless the stream's task was cancelled.
    func close() {
        continuation.finish()
        if Task.isCancelled {
            task.cancel()
        }
    }

    /// Ends the queue and waits until every notification received was handled.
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
