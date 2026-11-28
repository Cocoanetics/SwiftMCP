# Events vs. subscriptions/listen

How MCP Events relate to `subscriptions/listen`, and which of SwiftMCP's server-sent notifications stay where they are.

## Overview

Protocol revision `2026-07-28` offers two distinct ways for a server to tell a client that something happened:

| | `subscriptions/listen` | Events (`events/*`) |
|---|---|---|
| Purpose | Stream of *protocol* notifications (list changes, resource updates) | Subscriber-driven delivery of *application* events |
| Transport | A long-lived response stream on the open connection | Poll and push on that same connection, or a webhook POST to a callback URL |
| Lifetime | Lives as long as the stream | Poll and push resume from a cursor. A webhook subscription expires and the subscriber renews it |
| Authentication | The connection | The connection for poll and push. Standard Webhooks signing for webhook (`webhook-id`, `webhook-timestamp`, `webhook-signature`) |
| Methods | `subscriptions/listen` | `events/list`, `events/poll`, `events/stream`, `events/subscribe`, `events/unsubscribe` |

The wire models live in `Models/Events` (``MCPEventsExtension``, ``EventDescriptor``, ``EventsPollParams``, ``EventsStreamParams``, ``EventsSubscribeParams`` and friends). Servers declare types with ``MCPEvent``, advertise them when the negotiated profile has ``MCPFeature/events``, and deliver matching occurrences with ``MCPEventProviding/emit(_:_:eventId:attributes:)``. Clients use ``MCPServerProxy/listEvents(cursor:)``, ``MCPServerProxy/pollEvents(name:arguments:cursor:maxAgeMs:maxEvents:)``, ``MCPServerProxy/streamEvents(name:arguments:cursor:maxAgeMs:heartbeatMs:reconnect:)``, ``MCPServerProxy/subscribeEvent(name:arguments:delivery:cursor:maxAgeMs:ttlMs:)`` and ``MCPServerProxy/unsubscribeEvent(name:arguments:delivery:)``. See <doc:Events>.

## `events/stream` and `subscriptions/listen`

Both are long-lived requests the client opens on a connection it already
has. A subscriber behind NAT can use either. They carry different traffic.

| | `subscriptions/listen` | `events/stream` |
|---|---|---|
| What arrives | Protocol notifications: list changes, resource updates, and `notifications/subscriptions/acknowledged` | One application event: `notifications/events/active`, `event`, `heartbeat`, `error`, and `terminated` |
| Selection | Which protocol notifications to receive, plus resource URIs | The event name, plus a filter that matches the event's `inputSchema` |
| Resume | Re-open the request for the current filter. This is the protocol-notification stream, separate from the application-event log | A cursor names a position in ``MCPEventProviding/eventLog``. Opening `events/stream` again with that cursor replays what was missed, and `truncated` reports a position the log no longer has |
| Liveness | The request stays open with the connection | `active` grants `heartbeatMs`. After three silent intervals the client abandons the stream and opens a new one from the last cursor |

Poll (`events/poll`) is the same log and cursor without holding a stream.
Webhook (`events/subscribe`) is the mode that leaves the connection: the
server POSTs to a public HTTPS callback. `subscriptions/listen` remains the
path for protocol notifications.

## Inventory of what SwiftMCP sends today

| Notification | Sent by | Consumer |
|---|---|---|
| `notifications/progress` | `Session.sendProgressNotification` | The client that issued the request carrying the progress token |
| `notifications/message` (log) | `Session.sendLogNotification` | `MCPServerProxyLogNotificationHandling`, installed with `setLogNotificationHandler(_:)`; filtered by session log level (legacy) or per-request `logLevel` (modern) |
| `notifications/tools/list_changed`, `notifications/resources/list_changed`, `notifications/prompts/list_changed` | `Session` helpers and `SessionManager` broadcasting | Legacy: sessions on the standalone GET stream. Modern: `subscriptions/listen` streams |
| `notifications/resources/updated` | `Session.sendResourceUpdated`, `SessionManager` broadcasting | Clients subscribed to the URI (`resources/subscribe` legacy, `subscriptions/listen` modern) |
| `notifications/subscriptions/acknowledged` | `MCPServer` listen handling | The client that opened `subscriptions/listen` |
| `notifications/cancelled` (received) | — | The server, to cancel in-flight requests |
| Application-defined methods, such as `notifications/runStatusChanged` | An application server | Typed client handlers registered with `MCPServerProxy.setNotificationHandler(_:as:handler:)` |

The README's `RunStatusUpdate` example uses `setNotificationHandler(_:as:handler:)` to receive `notifications/runStatusChanged`. `Tests/SwiftMCPTests/ProxyLogNotificationTests.swift` exercises both that custom notification path and the log-notification handler. These are existing consumers of structured JSON-RPC notifications. An application event that subscribers resume by cursor belongs on Events (poll, push, or webhook) instead.

`LogMessage.data` can also carry structured JSON. The demo server uses it for roots-change logs in `DemoServer.swift` and elicitation diagnostics in `DemoServer+ElicitationSchemas.swift`. Those messages remain logging, even when their data is structured.

## Migration decision

- **Built-in notifications stay JSON-RPC notifications.** Progress is tied to a request token, logs remain observability messages, and list-changed and resource-updated notifications feed `subscriptions/listen` on modern connections. Cancellation and listen acknowledgements remain protocol control messages. Tool responses also remain tied to their requests.
- **Prefer Events for durable subscribed application events.** A domain event such as a failed CI run can move from a custom notification to a named, schema-defined event. Poll and push deliver it over the client's connection and resume from a cursor; webhook delivers it to a public callback after that connection closes. Subscription filters, cursor retention, callback verification, renewal and signed delivery are part of that migration. Events are a separate channel from an arbitrary JSON-RPC notification.
- **Existing custom handlers stay supported.** `setNotificationHandler(_:as:handler:)` remains appropriate for application notifications consumed over an open connection, including the README's `notifications/runStatusChanged` example. Applications can adopt Events for suitable use cases without changing existing notification consumers.
- **No deprecation or automatic compatibility adapter.** This change does not mirror Events onto legacy notification methods or turn existing notifications into poll, push, or webhook deliveries. Applications that adopt Events retain their existing notification path for older clients as needed; Events require the modern protocol profile described below.

## Protocol and version gating

Events are a modern-era feature only: ``MCPFeature/events`` is in the `2026-07-28` profile and absent from every legacy profile (`2024-11-05` through `2025-11-25`). Runtime code must branch on `profile.has(.events)` rather than on version strings. Legacy sessions keep their existing notification behaviour unchanged.
