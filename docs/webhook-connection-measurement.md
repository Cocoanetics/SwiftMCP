# Webhook connection-close measurement (#465, #479)

Serial webhook sessions are not established safe from curl 8.9.1's early socket
close. #479 is **part of #465** and must not close it. This measurement itself implemented no production mitigation. The separate
#494 defense and its evidence requirements are documented in
[windows-webhook-session-defense.md](windows-webhook-session-defense.md).

## Comparison

The earlier programs were recovered from `i465/probe/p.c` and `q.c`; `q.c`
adds answer delay and jitter. Both start the next request **after** removing and
cleaning up the finished easy handle. They use random local origins, persistent
HTTP/1.1 connections, `CURLMOPT_MAX_HOST_CONNECTIONS = 0`, and curl's default
connection-cache limit (four times the number of easy handles). Neither sets
`CURLMOPT_MAXCONNECTS`. Their server responds per socket read, which does not
correctly frame HTTP requests. `q.c` honors a request's `Connection: close`.

The later seven-server program underlying the PR's original 0/90 claim could
not be recovered. Its exact delay, handle-removal order, connection options,
reuse and counting implementation therefore cannot be compared. The original
description says it counted closes before socket-watch removal, used seven
persistent receivers and 600 requests/process, and had no request failures.
**The difference producing 0/90 remains unexplained.** That result cannot
justify the claim that webhooks need no mitigation.

The retained [comparison program](diagnostics/webhook-connection-probe.c) adapts
`q.c` to frame complete Content-Length requests, retain surplus bytes, and
finish partial writes. It always keeps connections open, including when a POST
asks for `Connection: close`. It gives requests a 10-second limit and records
request failures separately. The webhook setting adds that header and a POST
body; the earlier setting uses GET. Both use the same libcurl and event loop.
No redirect or stream options were used in these measurements.
`SharedFoundationSessions.makeIsolatedSession` also sets the per-host limit to
zero; this is the configuration used by `WebhookFoundationSession`.

An early close is counted in `CURLOPT_CLOSESOCKETFUNCTION` when the socket
still has a nonzero watch recorded by `CURLMOPT_SOCKETFUNCTION`, before any
`CURL_POLL_REMOVE`. The subsequent removal is counted separately. These counts
exclude process teardown. This is the earlier program's counting method.

## Results on 28 December 2026

macOS, static curl **8.9.1**, plain HTTP, one request at a time per multi handle,
600 requests per process, **30 independent processes per row**. All immediate
settings and the delayed setting each completed 18,000 replies with zero request errors. Every early close
in these rows was followed by a REMOVE notification after the close.

| Program / setting | Processes with early close | Early closes | Connections opened |
| --- | ---: | ---: | ---: |
| Original q.c, five servers, immediate GET | 30/30 | 2,502 | 3,742 |
| Original q.c, eight servers, immediate GET | 30/30 | 4,345 | 9,097 |
| Common program, five servers, immediate GET | 30/30 | 3,218 | 3,734 |
| Common program, eight servers, immediate GET | 30/30 | 6,205 | 8,964 |
| Common program, seven servers, immediate webhook POST, close ignored | 30/30 | 5,657 | 7,729 |
| Common program, eight servers, GET after 5–10 ms | 0/30 | 0 | 9,013 |

Connections opened are fewer than requests, confirming reuse even with the
webhook header. Each process retains four connections at measurement end.

## Relation to WebhookFoundationSession

The router frees its serial session in `didCompleteWithError`, after forwarding
the callback to the collector. A new task can then start immediately. The
measurement removes the finished easy handle before starting another request;
it does not rely on overlap between the old and new handles. Early eviction
can happen inside `curl_multi_socket_action`, before the DONE message is read
and before completion is delivered. Waiting for the completion callback cannot
prevent a close that has already occurred.

In curl 8.9.1, `Curl_conncache_return_conn` may evict the oldest idle connection
when the cache exceeds four times `num_easy`. `Curl_conncache_extract_oldest`
compares connection ages in whole milliseconds, and ties keep the first hash
entry visited. An immediately completed connection can tie older connections
and be selected while still watched. Multiple simultaneous requests are not a
necessary condition. This is consistent with the earlier immediate/delayed
measurements; it does not explain the missing later program's 0/90 result.

This is curl-only evidence, **not a Windows crash-rate measurement**. It does
not cover Foundation delegate cancellation at the response head or body limit,
TLS, or HTTP/2. The regression test exercises bounded-body responses; one green
CI invocation would not establish safety for all webhook paths. The previous
Windows job ended in the separate swift-nio assertion (#468/#474) after this
test started, with no result for it.

## Proposed follow-up (not implemented)

Keep the existing collector/router path and all redirect, head-only, size,
cancellation, timeout and completion-order behavior. On affected Windows
versions, bind each serial session permanently to one origin and impose a
fixed global cap on retained sessions, including busy sessions. At the cap,
reject admission with an explicit local resource error instead of allocating
another session or reassigning one to another origin. This avoids an unbounded
subscriber-controlled per-origin pool, but can permanently exhaust origin
capacity. A maintainer must choose the cap and admission behavior, and the
candidate needs Windows measurements before it is adopted. No mitigation is
built here.

## Reproduction

Use an unmodified static curl 8.9.1 built without TLS. Supply its include and
library paths to clang, and put the executable and logs under the external
MissionControl build folder. Link CoreFoundation, CoreServices and
SystemConfiguration on macOS. Run each command in **30 separate processes**:

```text
probe 0 1 600 0 5 0 0 0 0
probe 0 1 600 0 8 0 0 0 0
probe 0 1 600 0 7 1 0 0 0
probe 0 1 600 0 8 0 0 5000 5000
```

Arguments are: per-host connection limit, simultaneous requests, rounds, open
streams (unused: zero), origins, close-header/POST flag, redirect (unused: zero),
answer delay in microseconds, jitter in microseconds. The receiver deliberately
ignores the close header. No global cache override is set. Run sequentially to
avoid port exhaustion and keep process failures/timeouts separate from early
close counts.
