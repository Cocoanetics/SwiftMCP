# Webhook connection-close measurement (#465, #479)

Serial webhook sessions are not established safe from curl 8.9.1's early socket
close. #479 is **part of #465** and must not close it. No production mitigation
is implemented in this PR.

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

## Post-#479 local origin comparison

A new build of unmodified static curl **8.9.1**, without TLS or HTTP/2,
ran the retained correctly framed probe on macOS, with immediate webhook-style
POSTs and receivers ignoring `Connection: close`. Each row is 30 independent
processes, one transfer at a time, 600 requests per process. All 90 processes
exited successfully within their 20-second process deadlines. [Raw process
reports](diagnostics/webhook-origin-probe-results.json) retain each result.

| Origins | Processes with early close | Replies | Request errors | Connections opened | Early closes / subsequent REMOVE |
| --- | ---: | ---: | ---: | ---: | ---: |
| 1 | 0/30 | 18,000 | 0 | 30 | 0 / 0 |
| 4 | 0/30 | 18,000 | 0 | 120 | 0 / 0 |
| 7 | 30/30 | 18,000 | 0 | 7,820 | 3,594 / 3,594 |

These counts support testing origin binding, but do not establish Windows crash
reduction, safe session retirement, TLS behavior, or universal safety with one or
four origins. They measure curl socket watches rather than Dispatch or Foundation.
The diagnostic library's initial default build enabled unused LDAP support and
printed Apple LDAP deprecation warnings. Rebuilding with LDAP/LDAPS disabled
removed those warnings; the final diagnostic library and probe compiled without
warnings. No dependency source was patched or upstream report posted.

## Post-#479 measurement gate

The measurement branch starts at main **001e67fc13fdccb14aa7e1f4a3446598b19d5cb7**.
It changes no production code or CI workflows. Main ignores `Package.resolved`;
this branch temporarily tracks the existing local resolution for repeatability,
without resolving upgrades. SwiftCross is **1.5.0 /
126c4e7773c20b1310a7a1c53666b33227f15265** in that snapshot. The unmeasured main
revision has a 1.5.0 minimum, not a recorded resolved revision. There is no mitigation candidate or before/after crash-rate
claim in this phase. #465 remains open; request timeouts remain separate in #471.

Source assumptions checked for this gate:

- [curl 8.9.1 conncache.c](https://github.com/curl/curl/blob/curl-8_9_1/lib/conncache.c):
  `Curl_conncache_return_conn` defaults to `num_easy * 4`, then extracts the oldest
  connection when over capacity. The age comparison uses whole milliseconds.
  One serial transfer across several origins can therefore trigger eviction;
  this does not prove that every early socket close has this cause.
- [Foundation 6.4.2 MultiHandle.swift](https://github.com/swiftlang/swift-corelibs-foundation/blob/swift-6.4.2-RELEASE/Sources/FoundationNetworking/URLSession/libcurl/MultiHandle.swift)
  and [EasyHandle.swift](https://github.com/swiftlang/swift-corelibs-foundation/blob/swift-6.4.2-RELEASE/Sources/FoundationNetworking/URLSession/libcurl/EasyHandle.swift):
  the multi handle configures host limits and pipelining, with cache-size settings
  left as TODOs. Its close callback schedules socket closure; teardown retains a
  socket reference until Dispatch cancellation handlers finish. The implementation
  explicitly assumes curl unregisters before requesting closure. No public
  URLSession cache-size/reuse option was found in these wrappers; this is source
  review, not proof that no workaround exists elsewhere.
- SwiftCross 1.5.0 `StreamingSessionPool.swift` and `URLSession+AsyncBytes.swift`
  were read from the resolved revision. Sessions match by origin/configuration;
  only idle sessions are bounded (8 by default), with 60-second lifetime and
  5-second quiet period. Retirement removes entries under the lease lock, retains
  closing resources, calls `finishTasksAndInvalidate`, then releases after
  `didBecomeInvalidWithError` via the pool queue. Active sessions are unbounded.
  Its retirement guard is **Windows compiler <6.5**, not just 6.4.x. The planner's
  narrower retirement range must be settled before any production change. This
  review does not newly verify bundled curl versions or TLS retirement safety.

At baseline head `8fd0078`, `WebhookWindowsMeasurement` is temporary test-only
instrumentation. The unchanged
Windows full-trait test step runs 30 independent child processes selected by an
exact suite filter and protected against recursive orchestration by an environment
sentinel. macOS runs one child as a harness smoke check. Each child uses the real
`URLSessionWebhookTransport`, seven ephemeral loopback origins, immediate HTTP/1.1
responses that ignore `Connection: close`, and 60 rounds of ten concurrent POSTs
(600 attempts, half head-only and half bounded to 4096 bytes). The receiver frames
complete Content-Length requests, retains surplus bytes, and finishes partial
writes. Bounded replies must echo the request identity. No retries are added.

Each request has a **1-second whole-response deadline**. Each process has a
**45-second deadline**, after which the parent terminates and reaps it. Process
outcomes include exit status and termination reason (not raw NTSTATUS), explicit
illegal-instruction plus `dispatch.dll` signature, other abnormal exits, deadline
kills, and missing `BODY_RESULTS` markers. Full child output is retained in the CI
log, including crash banners and per-round counts. Request -1001s, other errors,
server request counts, opened connections, and connections active at the final
marker are separate observations. Crashes/deadlines are measured outcomes; harness
invariants fail the test. Ordinary tests are unchanged and still run.

Aggregate request rates must use complete reports with their denominator; partial
progress from crashed/killed processes must be listed separately. A -1001 is not
individual proof of a lost reply. A body marker does not establish a clean exit.
This harness does not trace socket-close/removal ordering. Plain HTTP only: **TLS,
HTTP/2, real DNS, and production HTTPS receiver behavior remain unmeasured**.

### Windows baseline result and fallback gate

The [baseline Windows job](https://github.com/Cocoanetics/SwiftMCP/actions/runs/52403414002/job/162097347440)
passed at PR head **8fd007808547c33a03fcbdeab331989e18cefbd4**. Actions tested
merge ref **00f77f6740f4cfa3ab9bd4053f0a483952ce4fec**, as recorded by
`GITHUB_SHA`. Swift **6.4.2**, x86_64, image **windows-2025-vs2026 /
20261213.340.1**, OS build **26100**. Resolution logged SwiftCross **1.5.0**;
the committed snapshot pins **126c4e7773c20b1310a7a1c53666b33227f15265**.
[Retained log extracts](diagnostics/webhook-windows-baseline.txt) contain every
per-process result, body-results report, timeout event and summary.

| Baseline outcome | Count |
| --- | ---: |
| Independent processes / clean exits | 30 / 30 |
| Explicit dispatch illegal-instruction signatures | 0 |
| Process deadlines / incomplete body reports / other abnormal exits | 0 / 0 / 0 |
| Complete body reports | 30 |
| Requests attempted / recorded by receivers | 18,000 / 18,000 |
| Successful responses | 17,999 |
| Request -1001s / processes observing them | 1 / 1 |
| Other request errors | 0 |
| Connections opened | 12,929 |

Observed crash rate is **0/30** for this setting; request timeout rate is
**1/18,000 (0.0056%)**, separately. Process 7 observed the timeout (sender 9,
round 49). There is no censored process progress to add. The timeout alone does
not establish a lost reply (#471). Zero crashes does not establish safety or
contradict the curl-only early-close result. The log's `warning:` matches were
verbose manifest compiler-command echoes, with no source diagnostic identified.

At `7c25a32` the diagnostic ran the planned fallback: **eight origins,
bounded-body responses only, 90 independent Windows processes**, still 60 rounds
of ten concurrent POSTs (600 requests per process), immediate replies, no retries,
a 4096-byte response limit, one-second request deadlines, and 45-second process
deadlines. All counters and the correctly framed receiver are retained; macOS
runs one child as a smoke check. The child sentinel identifies this setting as
`fallback-eight-bounded`. The workload differs from the baseline in origin count,
response mode and sample size; neither revision contains a mitigation, so this
is not a before/after mitigation comparison. Dependency pins are unchanged.

### Windows fallback result

The [fallback Windows job](https://github.com/Cocoanetics/SwiftMCP/actions/runs/52408088817/job/162140272081)
completed the measurement at PR head **7c25a32c53da3b64f93178fe2ea403ebae16f446**,
tested as merge ref **5e77586284c2f3c0950f073e21120fddd8c98dc8**. Swift **6.4.2**,
SwiftCross **1.5.0** and image **windows-2025-vs2026 / 20261213.340.1** match the
baseline. The run's first attempt had stopped during package resolution, before
building anything; the second resolved the same `Package.resolved`.
[Retained log extracts](diagnostics/webhook-windows-fallback.txt) contain every
per-process result, body-results report and timeout event, and the summary.

| Fallback outcome | Count |
| --- | ---: |
| Independent processes / clean exits | 90 / 90 |
| Explicit dispatch illegal-instruction signatures | 0 |
| Process deadlines / incomplete body reports / other abnormal exits | 0 / 0 / 0 |
| Requests attempted / recorded by receivers | 54,000 / 53,568 |
| Successful responses | 53,568 |
| Request -1001s / processes observing them | 432 / 8 |
| Other request errors | 0 |
| Connections opened | 40,630 |

- **Crashes:** 0/90 still allows a rate of up to 3.3 % per process, and the
  baseline's 0/30 up to 9.5 % (one-sided 95 %, independent processes).
- **Timeouts:** 0.80 % of requests, separately from crashes (#471). In each of the
  eight affected processes the receivers counted exactly as many requests as
  succeeded, so the timed-out ones were never counted as received. The affected
  processes ran close together (36, 37, 38, 42, 76, 77, 78, 82), beside the rest of
  the suite. Machine load is possible, but not shown.
- **Comparison:** the settings differ in origins, response mode and sample size,
  so the difference in timeouts can't be put down to one of them.
- **The job failed** on one check outside the measurement:
  `unfinishedRedirectDeadline()` expected the server to have sent something within
  its 0.5 s limit. This branch doesn't change that test. Its cause is not known.

Both samples are plain HTTP. No production candidate or retirement stress is
included. With no crash in 120 processes, a mitigation would be prevention; these
figures can't show that it reduces crashes. On 29 December 2026 the maintainer
decided to **measure HTTPS first**. This PR must not merge or close #465, and
auto-merge stays off.

### HTTPS measurement

The diagnostic now repeats both workloads over HTTPS, with the unchanged transport:
90 processes with eight receivers and bounded bodies, then 30 with seven receivers
and mixed responses. Request count, order and all time limits stay the same.

- **TLS on the client:** Swift 6.4.2 builds curl for Windows with Schannel and
  without HTTP/2 (`utils/build.ps1`), so HTTP/2 can't occur there.
- **Receivers:** [webhook-tls-receivers.py](diagnostics/webhook-tls-receivers.py),
  one Python process per measured process. swift-nio-ssl has no Windows support.
  They answer immediately, frame requests completely, keep surplus bytes and
  ignore `Connection: close`, like the plain ones. They also count handshakes,
  failed handshakes, resumed sessions and TLS versions.
- **Trust:** a throwaway CA, made for each run, whose certificate for 127.0.0.1
  names a revocation list served on loopback, because Schannel checks revocation.
  The CA is added to the machine's trusted roots only on GitHub-hosted Windows
  runners, and removed afterwards. Certificate checks are not switched off.
- **Gate:** one request through the real transport must succeed first. Otherwise
  the test fails without a measurement.
- **Budget:** 14 minutes for both settings, because the job ends after 45. A
  setting that runs out of time fails the test and counts as incomplete.
- **Difference to the plain samples:** the receivers run in a process of their own
  instead of the measured one, besides TLS itself. So a different result can't be
  put down to TLS alone.
- **macOS** runs one plain-HTTP process per setting as a smoke check, because it
  doesn't trust the CA. The Windows trust gate passed in the job below.

Loopback receivers don't cover real certificates, networks or public servers.

### Completed HTTPS result and disposition

The [HTTPS Windows job](https://github.com/Cocoanetics/SwiftMCP/actions/runs/52422802131/job/162162704277)
tested head **e58a7765604370aa61d0dd785559f9216a288f08**, Actions merge ref
**34648321f6aa1554bc26b4c4b817cee7c10959a5**, on image **win25-vs2026 /
20261213.340.1**. The unchanged transport completed **120 clean processes and
72,000 successful requests**, with every request recorded by its receiver.
[Retained log extracts](diagnostics/webhook-windows-https.txt) include all 120
body reports and process outcomes, both summaries, and trust/authority results.

| HTTPS outcome | Eight origins, bounded | Seven origins, mixed |
| --- | ---: | ---: |
| Independent processes / clean exits | 90 / 90 | 30 / 30 |
| Dispatch traps | 0 | 0 |
| Process deadlines / incomplete reports / other abnormal exits | 0 / 0 / 0 | 0 / 0 / 0 |
| Successful responses / attempts / receiver requests | 54,000 / 54,000 / 54,000 | 18,000 / 18,000 / 18,000 |
| Request timeouts (-1001) / other request errors | 0 / 0 | 0 / 0 |
| Handshakes / TLS 1.3 handshakes | 41,545 / 41,545 | 12,676 / 12,676 |
| Handshake errors / resumed sessions / TLS 1.2 handshakes | 0 / 0 / 0 | 0 / 0 / 0 |

The trust gate separately completed one request, with one TLS 1.3 handshake, and
the authority recorded one revocation-list fetch. Certificate checks stayed on.
The measured workload totals above exclude the trust request. The overall job
was red because an unchanged HTTP event-stream test failed while waiting for
cleanup (`MCPEventsRoundTripTests.swift:283`); **#486** owns that failure. No
ordinary test was skipped or changed to obtain this measurement.

Observed crash and request-timeout rates are zero in these HTTPS samples. This
does not establish universal safety or a mitigation's benefit. TLS 1.2, session
resumption, HTTP/2, public certificates, real networks, arbitrary receivers and
session-retirement stress remain unmeasured. HTTP and HTTPS also differ in
receiver process placement, so their results cannot isolate the effect of TLS.

The answered supervisor decision is **upstream report text for maintainer review**.
The [draft retained here](windows-foundationnetworking-upstream-report.md), also
[posted on #465](https://github.com/Cocoanetics/SwiftMCP/issues/465#issuecomment-8170884043),
separates historical crash samples and the instrumented socket trace from these
negative webhook results. Its Foundation-only reduction has local macOS smoke
checks, but has not been compiled or run on Windows; no historical crash rate is
attributed to it. A maintainer decides about posting upstream. No upstream post,
production mitigation or merge has been made; **#465 stays open and #482 remains
non-merging with auto-merge off**. Lost replies remain separate in #471. No new
scope decision is requested.

## Reproduction

Use an unmodified static curl 8.9.1 built without TLS. Supply its include and
library paths to clang, and put the executable and logs under the external
MissionControl build folder. Link CoreFoundation, CoreServices and
SystemConfiguration on macOS. Run each command in **30 separate processes**:

```text
probe 0 1 600 0 1 1 0 0 0
probe 0 1 600 0 4 1 0 0 0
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
