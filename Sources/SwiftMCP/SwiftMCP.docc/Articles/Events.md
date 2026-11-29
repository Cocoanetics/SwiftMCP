# Events

MCP Events let a server advertise application events and deliver each
occurrence by poll, push, webhook, or any combination of the three. They are
available on the modern protocol revision (`2026-07-28`) only. For how Events
relate to `subscriptions/listen` and existing JSON-RPC notifications, see
<doc:Events-vs-Listen>.

Webhook delivery needs a publicly reachable HTTPS callback. A subscriber
behind NAT cannot receive that POST. Poll (`events/poll`) and push
(`events/stream`) are opened by the client on the connection it already has,
so they work from behind NAT.

## Delivery modes

| Mode | Method | Pick it when |
|---|---|---|
| Poll | `events/poll` | The client is short-lived or cannot hold a stream. It asks for occurrences since a cursor and waits for the server's `nextPollMs`. |
| Push | `events/stream` | The client can hold an outbound stream and wants occurrences as they happen, with heartbeats and replay after a reconnect. |
| Webhook | `events/subscribe` | The subscriber has a stable public HTTPS endpoint and wants delivery while no MCP connection is open. |

One event may list any non-empty subset. Omit `delivery` to offer all three.

## Declare an event

Annotate a function with ``MCPEvent``. Its parameters become the subscriber
filter (`inputSchema`); its return type becomes the delivered payload
(`payloadSchema`). Pass `name:` when the wire name should differ from the
function name (for example a dotted name such as `ci.failed`). `delivery`
restricts the modes:

```swift
@Schema
struct CIFailedPayload: Sendable, Codable {
    let pipeline: String
    let branch: String
    let commit: String
    let url: String
    let message: String
}

@MCPServer
actor BuildServer {
    /// A continuous-integration run failed.
    /// - Parameter pipeline: Only failures from this pipeline.
    @MCPEvent(name: "ci.failed", delivery: ["poll", "push", "webhook"])
    func ciFailed(pipeline: String? = nil) -> CIFailedPayload {
        CIFailedPayload(pipeline: "", branch: "", commit: "", url: "", message: "")
    }

    /// A deployment finished. Webhook subscribers only.
    @MCPEvent(name: "deploy.finished", delivery: ["webhook"])
    func deployFinished() -> String { "" }
}
```

A poll, push, or subscribe request for a mode absent from that list fails
with JSON-RPC `-32026` Unsupported. The error data is
`{ "feature": "deliveryMode", "value": "<mode>" }`. ``MCPServerProxy`` throws
``MCPServerProxyError/unsupported(feature:value:)`` for that response. An
event with no `delivery` list accepts every mode.

## Publish an occurrence

``MCPEventProviding/emit(_:_:eventId:attributes:)`` validates the payload,
appends the occurrence to ``MCPEventProviding/eventLog``, fans it out to live
`events/stream` subscribers, and POSTs a Standard Webhooks–signed body to
each matching webhook callback.

## Client: polling

``MCPServerProxy/pollEvents(name:arguments:cursor:maxAgeMs:maxEvents:)`` reads
one page. Pass `nil` for `cursor` to start from now: the result carries the
position to persist and no backlog. Pass that `cursor` on the next call to
read what happened since. Each ``EventsPollResult`` includes:

- `events` — occurrences after the cursor, oldest first
- `cursor` — the position to store and send next time
- `truncated` — delivery starts later than the cursor you sent (a gap)
- `hasMore` — another page is waiting; poll again immediately
- `nextPollMs` — how long the server suggests waiting when `hasMore` is false

``MCPServerProxy/pollEventsLoop(name:arguments:cursor:maxAgeMs:maxEvents:minimumIntervalMs:sleep:)``
repeats that call. The sequence is pull-based: a poll is sent only when the
consumer asks for the next result, and each result carries the cursor to
persist. While `hasMore` is true the next poll follows immediately. Otherwise
the loop waits `max(nextPollMs ?? 1000, minimumIntervalMs)`, and never longer
than an hour, so a server can induce neither a tight loop nor an unbounded
wait. Cancelling the consuming task ends the loop.

```swift
let proxy = MCPServerProxy(config: .stdioHandles(server: server))
await proxy.setMeta(["accessToken": .string("alice")])
try await proxy.connect()

var cursor: String?
let page = try await proxy.pollEvents(name: "ci.failed", cursor: cursor)
cursor = page.cursor
if page.truncated == true {
    // Occurrences after the stored cursor were no longer available.
}
```

Poll and push require an authenticated caller. Set ``MCPServerProxy/meta``
with an `accessToken` (or connect over an authenticated transport). On a
legacy connection these methods throw before sending a request.

## Client: pushing

``MCPServerProxy/streamEvents(name:arguments:cursor:maxAgeMs:heartbeatMs:reconnect:)``
opens one long-lived `events/stream` request and yields ``EventStreamElement``
values:

| Case | Notification | Meaning |
|---|---|---|
| `active` | `notifications/events/active` | The stream is confirmed. `truncated` reports a gap. `heartbeatMs` is the interval the server granted. |
| `event` | `notifications/events/event` | One occurrence. Its `cursor` is the position after it. |
| `heartbeat` | `notifications/events/heartbeat` | The position the server has checked up to. |
| `error` | `notifications/events/error` | A recoverable failure. The stream stays open. |
| `terminated` | `notifications/events/terminated` | The subscription has ended. The sequence finishes and does not reconnect. |

Persist the last cursor seen on `active`, `event`, and `heartbeat`. A later
`pollEvents` or `streamEvents` call passes it back. `nil` starts from now.

The server's grant on `active` is the heartbeat interval that counts. If
nothing arrives for three times that interval, the client treats the stream
as dead, abandons it, and opens a new `events/stream` from the stored cursor.
Failed reconnects wait with exponential backoff and jitter. Pass
``MCPEventStreamReconnect/disabled`` to throw instead of reconnecting. The
waits are injectable so tests can advance them without sleeping on the wall
clock. `terminated` ends the sequence; it does not reconnect.

Cancelling the consuming task ends the request. Over Streamable HTTP the POST
is aborted. On stdio and TCP the client sends `notifications/cancelled` for
that request id.

```swift
let stream = proxy.streamEvents(name: "ci.failed", cursor: storedCursor)
for try await element in stream {
    switch element {
    case .active(let cursor, let truncated, _):
        storedCursor = cursor ?? storedCursor
        if truncated { /* the stored cursor had fallen out of the log */ }
    case .event(let occurrence):
        storedCursor = occurrence.cursor ?? storedCursor
    case .heartbeat(let cursor):
        storedCursor = cursor ?? storedCursor
    case .error:
        break
    case .terminated:
        break
    }
}
```

## Server replay log

Every ``MCPEventProviding/emit(_:_:eventId:attributes:)`` appends to
``MCPEventProviding/eventLog``. Poll and push both read that log. The default
is an ``MCPRingBufferEventLog`` private to the server: the latest `capacity`
occurrences of each event name (1024), none older than `retention` (one
hour), kept in memory and dropped when the process exits. Return another
``MCPEventLog`` when cursors must survive a restart:

```swift
nonisolated let replay = MCPRingBufferEventLog(capacity: 256, retention: 600)
nonisolated var eventLog: any MCPEventLog { replay }
```

Cursors are opaque. Reading from a cursor whose occurrences were evicted, or
from a cursor this log did not issue, sets `truncated` and continues from the
oldest retained occurrence. `maxAgeMs` on poll and stream is a replay floor
in milliseconds: occurrences older than that are left out, and `truncated`
is set when any were. The floor applies on top of the log's own retention.

``MCPEventProviding/eventPollInterval`` is the suggested `nextPollMs`.
``MCPEventProviding/eventPollMaxEvents`` caps one poll page; `hasMore` tells
the client to read the rest. ``MCPEventProviding/eventStreamConfiguration``
sets the heartbeat range the server will grant, the per-stream buffer, and
the clock push delivery waits on.

## ChatGPT Work

ChatGPT Work can subscribe to webhook Events. A manual interop checklist
lives in the repository at `docs/chatgpt-work-events-runbook.md`.
