# Server Capabilities

SwiftMCP servers can do more than just respond to tool calls. They can stream log messages and report progress of long running tasks. This article shows how to use these server-side features.

## Progress Reporting

When a client includes a `progressToken` inside the `_meta` field of a JSON‑RPC request the server can report progress back to the client. `RequestContext.current` exposes a `reportProgress(_:total:message:)` method which automatically sends a `notifications/progress` message using the session of the current request.

```swift
@MCPTool(description: "Performs a 30‑second countdown with progress updates")
func countdown() async -> String {
    for i in (0...30).reversed() {
        let done = Double(30 - i) / 30
        await RequestContext.current?.reportProgress(done, total: 1.0, message: "\(i) seconds remaining")
        if i > 0 { try? await Task.sleep(nanoseconds: 1_000_000_000) }
    }
    return "Countdown completed!"
}
```

## Structured Logging

`Session.current` represents the connection of the calling client. Use `sendLogNotification(_:)` to stream structured log messages while a request is executing. The demo server sends debug information for almost every tool:

```swift
await Session.current?.sendLogNotification(LogMessage(level: .info, data: [
    "function": "add",
    "arguments": ["a": a, "b": b]
]))
```

### Broadcasting Server Logs

Multi-client transports (`HTTPSSETransport`, `TCPBonjourTransport`, and `UnixSocketTransport`) also expose `broadcastLog(_:onlyToSessionsThatAsked:)` to push a log message to connected sessions at or above each session's `minimumLogLevel` (default `.info`).

By default, `onlyToSessionsThatAsked` is `false` and the broadcast goes to every connected session. Pass `onlyToSessionsThatAsked: true` to deliver only to sessions whose client explicitly asked for logs via `logging/setLevel` (tracked by `Session.hasRequestedLogging`):

```swift
await transport.broadcastLog(
    LogMessage(level: .info, message: "Background sweep completed"),
    onlyToSessionsThatAsked: true
)
```

A legacy client asks with `MCPServerProxy.setLogLevel(_:)`, including when it asks for `.info` (the default minimum level). The session's `minimumLogLevel` filter still applies. Modern (`2026-07-28`) sessions have no `logging/setLevel` request and use per-request `requestLogLevel` instead.

These capabilities let SwiftMCP servers provide rich feedback channels for clients during tool execution.
