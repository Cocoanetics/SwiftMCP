#if Client
/// Implement to learn when the server has ended an established Streamable HTTP session.
public protocol MCPServerProxySessionInvalidationHandler: AnyObject, Sendable {
    /// Called once per connection, whichever request or general stream first detects invalidation.
    /// Runs in its own task, so it may call `connect()` to reconnect and replay subscriptions.
    func mcpServerProxySessionInvalidated(_ proxy: MCPServerProxy) async
}

extension MCPServerProxy {
    /// Updates the session invalidation handler. Past events are not replayed;
    /// read `isSessionInvalidated` after installing a late handler.
    public func setSessionInvalidationHandler(_ handler: (any MCPServerProxySessionInvalidationHandler)?) {
        sessionInvalidationHandler = handler
    }

    internal func recordSessionInvalidationIfNeeded(_ error: Error, generation: Int) {
        guard case MCPServerProxyError.sessionInvalidated = error else { return }
        guard generation == streamGeneration, connectedSessionGeneration == generation,
              !isDisconnecting, !isSessionInvalidated else { return }
        isSessionInvalidated = true
        if let handler = sessionInvalidationHandler {
            Task { await handler.mcpServerProxySessionInvalidated(self) }
        }
    }
}
#endif
