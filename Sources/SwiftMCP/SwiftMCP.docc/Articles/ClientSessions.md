# Client Sessions

Observe ended Streamable HTTP sessions and reconnect a client proxy.

## Session invalidation

For session-based Streamable HTTP (`/mcp`), install an
`MCPServerProxySessionInvalidationHandler` to learn when the server has ended the
session. This also works with a generated `Server.Client(proxy:)`: the connection
owner receives the event even when a tool caller or the idle general notification
stream discovers it first.

```swift
actor ConnectionOwner: MCPServerProxySessionInvalidationHandler {
    func mcpServerProxySessionInvalidated(_ proxy: MCPServerProxy) async {
        do {
            try await proxy.connect()
        } catch {
            // Update the app's connection UI or schedule a later retry.
        }
    }
}

await proxy.setSessionInvalidationHandler(connectionOwner)
if await proxy.isSessionInvalidated {
    // Handle a session that ended before the handler was installed.
}
```

The proxy records `isSessionInvalidated` before scheduling the handler in its own
task, once per established connection. The handler may immediately call `connect()`;
reconnecting resets the state and replays recorded resource subscriptions. Installing
a handler does not replay a past event. Coordinate late-state handling and reconnects
in your connection owner if it also handles callbacks.

A session-bearing POST's HTTP 404 or a fresh general stream GET's HTTP 404 ends the
session. A rejected stream resume point is retried without its cursor first. Tool
callers still receive `MCPServerProxyError.sessionInvalidated`. Local `disconnect()`,
responses from a previous connection, and failed `connect()` attempts do not invoke
the handler; failed connects throw normally. TCP, Unix sockets, stdio, the older
`/sse` transport, and sessionless modern HTTP do not emit this session event.
