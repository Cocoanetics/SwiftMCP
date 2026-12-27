# Events

MCP Events let a server advertise application events and deliver each
occurrence by poll, push, webhook, or any combination of the three. All modes
are available on the modern protocol revision (`2026-07-28`). Servers can also
opt initialized legacy sessions into webhook Events. For how Events
relate to `subscriptions/listen` and existing JSON-RPC notifications, see
<doc:Events-vs-Listen>.

Webhook delivery needs a publicly reachable HTTPS callback. A subscriber
behind NAT cannot receive that POST. Poll (`events/poll`) and push
(`events/stream`) are opened by the client on the connection it already has,
so they work from behind NAT.

## Legacy webhook compatibility

To serve webhook Events to clients that use `initialize`, including
`2025-11-25`, opt in on your server:

```swift
@MCPServer
actor BuildServer {
    nonisolated var allowsLegacyEvents: Bool { true }

    @MCPEvent(delivery: ["webhook"])
    func buildFinished() -> String { "" }
}
```

``MCPServer/allowsLegacyEvents`` defaults to `false`. When enabled, supported
legacy sessions can call `events/list`, `events/subscribe` (including refresh)
and `events/unsubscribe` after initialization, without modern per-request
version metadata. `events/poll` and `events/stream` remain modern-only, even
when a legacy request supplies a conflicting modern `_meta` version.

Servers with declared events advertise top-level `capabilities.events: {}`
in `server/discover`, alongside the existing
`extensions["io.modelcontextprotocol/events"]` advertisement. Legacy
`initialize` advertises the top-level capability only when opted in and at
least one event exists; it omits the modern Events extension.

Subscribe and unsubscribe require an authenticated user or token principal.
An initialized session ID alone is insufficient. The session's authenticated
identity takes precedence over per-request metadata, and the subscription
store receives only its digest. Callback verification, subscription ownership,
refresh and expiration follow the same rules as modern webhook subscriptions.

## Delivery modes

| Mode | Method | Pick it when |
|---|---|---|
| Poll | `events/poll` | The client is short-lived or cannot hold a stream. It asks for occurrences since a cursor and waits for the server's `nextPollMs`. |
| Push | `events/stream` | The client can hold an outbound stream and wants occurrences as they happen, with heartbeats and replay after a reconnect. |
| Webhook | `events/subscribe` | The subscriber has a stable public HTTPS endpoint and wants delivery while no MCP connection is open. |

One event may list any non-empty subset. Omit `delivery` to offer all three.

## Payload wire format and compatibility

Events always send object `data`, and `events/list` advertises the matching
object `payloadSchema` for every event:

| Declared Swift payload | Wire `data` | Typed access |
|---|---|---|
| `String`, `Int`, or another scalar | `{"value": ...}` | `occurrence.payload(as: String.self)` |
| `[String]` or an array of objects | `{"items": [...]}` | `occurrence.payload(as: [String].self)` |
| `Void` (no return value) | `{}` | `occurrence.payload(as: Void.self)` returns `()` |
| Object | The original object | `occurrence.payload(as: MyPayload.self)` |

Objects with just a `value` or `items` property also pass through unchanged.
Typed access tries decoding the full object first, then its sole member if
necessary. `occurrence.data` always exposes the received JSON; accessing a
typed payload does not modify it. Incoming data from older servers retains
its raw scalar or array shape and can still be decoded with `payload(as:)`.

Nullable limitation: emitting a top-level `nil` optional or JSON `null` is
rejected before recording or delivery. Optional payload fields containing
`null` are also rejected when their advertised schema does not allow null.
Use a Void event for no payload, or omit optional object fields. Null filter
arguments still mean no constraint.

### Next-release compatibility note

Events now always send object data. Compared with 1.15.0, scalar event
payloads are wrapped as `{"value": ...}` and arrays as `{"items": [...]}`;
no-payload events use `{}`. Object payloads are unchanged. `events/list`
advertises the matching schema. Use `occurrence.payload(as:)` for the declared
Swift payload type. Top-level nullable payloads are unsupported; `nil` and
JSON `null` are rejected. This wire change applies to poll, push and webhook
delivery.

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

    /// A payload-free signal.
    @MCPEvent
    func refreshed() {}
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

```swift
try await server.emit("deploy.finished", "production") // data: {"value":"production"}
try await server.emit("refreshed")                     // data: {}
try await server.emit("refreshed", ())                 // also data: {}
```

With the `Server` trait, `emit` returns `[MCPEventDeliveryOutcome]`, one per
matching webhook subscription (empty if there are none). Without `Server`,
it returns the recorded `MCPEventOccurrence`, including its cursor. Both
variants record for poll and publish to live push streams. Typed
`payload(as:)` consumption requires the `Client` trait.

When `attributes` is omitted, filters match the normalized object `data`.
Declare a `value` filter parameter for scalar payloads and an `items` filter
parameter for arrays, for example:

```swift
@MCPEvent
func status(value: String? = nil) -> String { "" }

@MCPEvent
func batch(items: [String]? = nil) -> [String] { [] }
```

`arguments: .object(["value": .string("ready")])` matches an emission of
`"ready"`; `items` compares the complete array. Numeric filters convert integer,
unsigned integer and floating-point values to `Double` before comparing them,
including numbers nested in arrays or objects. This can lose precision for
large integers: `9007199254740992` (2^53) and `9007199254740993` compare equal.
Use string-valued filter parameters and attributes for identifiers that need
exact matching beyond this range.

Explicit `attributes` replace the default entirely, including when their
values conflict with the payload. Declare filter parameters with the names
and types you want subscribers to use.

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
for occurrence in page.events {
    let raw: JSONValue = occurrence.data // original object on the wire
    let payload = try occurrence.payload(as: CIFailedPayload.self)
    print(raw, payload.pipeline)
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
        let raw = occurrence.data
        let payload = try occurrence.payload(as: CIFailedPayload.self)
        print(raw, payload.pipeline)
    case .heartbeat(let cursor):
        storedCursor = cursor ?? storedCursor
    case .error:
        break
    case .terminated:
        break
    }
}
```

## Webhook callback verification

`events/subscribe` stores a subscription only after its callback proves it is
controlled by the subscriber. The server POSTs a signed
`{"type":"verification","challenge":"…"}` body, with a fresh `webhook-id` and
the `x-mcp-subscription-id` the subscription will have, through the same URL
policy and transport as deliveries: HTTPS, public addresses, one attempt, no
redirects. The receiver answers 2xx with the challenge echoed, either as
`{"challenge":"…"}` or as plain text.

A success is remembered per caller and callback URL for
``MCPEventDeliveryConfiguration/verificationCacheTTL`` (up to
``MCPEventDeliveryConfiguration/verificationCacheMaxEntries`` pairs), so
refreshes skip the challenge. A failure stores nothing and answers JSON-RPC
`-32015` CallbackEndpointError whose `data.reason` is `challenge_failed`,
`timeout` or `unreachable`. A custom ``MCPWebhookTransport`` must implement
the `maxResponseBytes` variant of `post` to read the echo.

```swift
// In a receiver: answer the challenge before handling occurrences.
try WebhookSigner(secret: secret).verify(headers: headers, body: body)
if let check = try? JSONDecoder().decode(WebhookCallbackVerification.Challenge.self, from: body),
   check.type == WebhookCallbackVerification.challengeType {
    return (200, try JSONEncoder().encode(["challenge": check.challenge]))
}
```

## Webhook consumption

Verify the signature against the exact received body bytes before decoding.
The webhook body is the same occurrence object used by poll and push;
webhooks carry the cursor on the occurrence and the subscription id in the
`x-mcp-subscription-id` header. Push carries the subscription id in `_meta`;
poll carries its cursor on the page rather than each occurrence.

```swift
// In a receiver built with the Server and Client traits:
try WebhookSigner(secret: secret).verify(headers: headers, body: body)
let occurrence = try JSONDecoder().decode(MCPEventOccurrence.self, from: body)
let raw = occurrence.data // e.g. {"value":"production"}
let deployment = try occurrence.payload(as: String.self) // "production"
```

Keep the captured bytes for signature verification; re-encoding JSON may
change them. Each subscription delivery gets an independent random `webhook-id`,
separate from the body’s `eventId`. Receivers deduplicate on `webhook-id`. Retries
reuse that ID and the serialized body, with a freshly generated timestamp and signature.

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
