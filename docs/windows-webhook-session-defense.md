# Windows webhook origin sessions (#494)

Windows Swift 6.1–6.4 builds bind each serial webhook URLSession to a normalized
scheme, host and effective port. Paths, credentials, query strings and webhook
secrets are not pool keys. Cookies, credential storage, caches, redirects,
head-only delivery, bounded callback responses and the existing wall-clock
cancellation path remain unchanged. MCPWebhookTransport stays replaceable.
There are no dependencies or changes to the Server trait boundary, MCP calls,
#471's lost-reply handling or #474's server selector.

At most 64 sessions are live, including busy and retiring sessions. Admission
uses a FIFO continuation queue: no newly arriving request can bypass an older
waiter or steal a slot whose retirement it requested. Cancellation and the
original deadline remove waiters, without polling or replaying requests.
A local deadline expiry throws MCPWebhookAdmissionError.capacityUnavailable,
not a receiver timeout. Deliveries report only requests actually attempted and
do not record a receiver failure or disable a subscription for local capacity.
Callback verification reports local_capacity when no request could be admitted.

The engine reserves capacity through MCPWebhookTransport.admitted before its
final URL validation, activity recheck and signing. Custom transports retain
their default behavior through the protocol's default implementation. An unused
reservation returns its slot on release; once a task starts, only its final
callback releases it. Preparation and response collection share the original
deadline. Normal completions retain at most 16 idle sessions, retiring the least
recently used idle sessions to leave concurrency headroom.

The delegate queue is explicitly serial. Release is enqueued behind the final
task callback, including cancellations, head-only and bounded-body completion.
Invalidation uses finishTasksAndInvalidate only after that release. A retiring
session occupies its slot until an operation behind didBecomeInvalid removes
it. A caller returning early does not free capacity. This is completion-driven
idle retirement; there is no background timer or age-based expiration.

The selector is deliberately limited to Windows Swift <6.5, the
affected curl 8.9.1 toolchain lines. Apple and other platforms keep
their existing transport behavior. Do not extend the selector by compiler
version alone: newer curl versions have a separate pooled-TLS teardown abort
(swift-corelibs-foundation #5203). The process-lifetime sessions elsewhere
remain necessary until that fault is resolved.

## Verification and adoption

WebhookOriginSessionPoolTests deterministically covers normalized origin keys,
128 concurrent admissions against the 64 cap, bounded capacity while all sessions are
busy, no reuse across origins, delayed invalidation acknowledgements and
recovery of capacity. Existing lifecycle tests cover cancellation before
starting and during connection setup, timeouts, redirects and response limits.

The Windows CI job runs the full suite with the HTTPS suite excluded, then
requires the dedicated WebhookHTTPSRetirementTests invocation to pass as well.
The lifecycle and HTTPS suites use the exclusive loopback gate so their child
requests cannot collectively exhaust the global cap. The Python fixture offers
72 loopback TLS origins and deliberately ignores Connection: close. Three rounds
of fully consumed keep-alive echoes assert reuse of the same connection, verify
it remains open before eviction, and require the first 200 connections to close
after their sessions retire while the last 16 stay open. Server-side connection
IDs, response records and EOF records provide independent evidence in addition
to the pool retirement counter. Head-only, bounded reads, cancellation and
deadline checks follow in a separate phase, so they cannot empty the connections
whose retirement is being measured.

No certificates or keys are committed. The dedicated launcher rejects every
runner except disposable GitHub-hosted runners before mutating trust. It creates
a random one-day, non-CA loopback certificate/key under RUNNER_TEMP, records its
thumbprint before adding disposable-machine trust, and exports SSL_CERT_FILE only to
the dedicated test process and its fixture child. Cleanup runs both in finally
and in a separate always() workflow step on failure/cancellation; disposable
host teardown covers forced job termination where no further step can run.
The regular full suite and Client-only gates run without fixture trust.
Production TLS verification is unchanged.

Windows execution is required before adoption; the local macOS checks cannot
establish Windows TLS teardown safety. This change claims no measured crash-rate
improvement. The curl-only measurement in webhook-connection-measurement.md is
historical evidence, not a Windows HTTPS result. #482 remains separate and
unmerged; no upstream post or release is part of this change.

## Removal criteria

Remove the Windows special case only after the supported Windows toolchain has
an upstream Foundation/curl fix for watched-socket eviction, and repeated
Windows HTTPS pressure, cancellation and pooled-connection eviction tests pass
with the special case disabled. Check pooled-TLS teardown separately before
allowing session destruction on a newer curl. Retain redirect, privacy, deadline,
head-only, bounded-response and Client-only dependency gates during that change.

Admission regressions exercise busy and retiring saturation, callback-ordered
capacity recovery, cancellation, deadline expiration and refusal to allocate
after the deadline. The exclusive loopback gate also has a deterministic
handoff regression: queued exclusive holders must enter one at a time.

The shared admission deadline uses DispatchTime uptime and nanosecond sleeps,
including test sources, preserving the iOS 15 minimum without Clock availability
annotations. The Python fixture exits on an explicit stop file, independent of
inherited stdin handles, and has an independent 120-second watchdog. The test
writes its completion marker only after successful fixture shutdown. The Windows
launcher enforces a four-minute process deadline and records the owned Swift
process identity so finally/always cleanup can terminate its process tree before
removing trust and private fixture files. A successful zero-test invocation or
watchdog exit cannot produce accepted completion evidence.

Trust import uses the hosted-only, noninteractive certutil machine-store path
previously exercised by #482. It never uses the current-user X509Store.Add path
that can display an interactive confirmation. Import/removal commands have a
30-second process bound and remove only the recorded thumbprint. Phase messages
distinguish certificate generation, trust import, test launch, marker validation
and cleanup. The entire isolated workflow step has a six-minute hard timeout,
including pre-test setup; the independent always() cleanup step has two minutes.
These changes affect only a disposable GitHub-hosted Windows job, never an
operator's trust store. TLS certificate verification remains enabled.

### Completed Windows evidence before the workflow merge

The Windows job [162537771736](https://github.com/Cocoanetics/SwiftMCP/actions/runs/52531960419/job/162537771736)
passed on head `4fa29cfa54028528e04e3bfdbd960b9dcc49ed1c`. The isolated HTTPS
suite passed in 9.285 seconds and emitted the required marker:
`connections=216, evicted=200, retained=16`. Both exact-thumbprint trust removal
and independent cleanup completed. This is retirement/functional evidence,
not a measured crash-rate comparison or a claim of universal TLS safety.
The workflow merged from #502 retains the Studio opt-in routing, Swift Testing
framework guard, disabled index stores and XCTest discovery; the isolated HTTPS
launcher uses those same flags. The combined head must pass CI again.

The opt-in Windows HTTPS suite additionally fills the real pool with 64 held
POSTs across 24 origins, verifies a cancelled and an expired waiter send nothing,
then queues 32 more head-only POSTs. It checks all 96 unique arrivals, no replay,
the 64 live-session bound, final callback drainage and retirement after head
cancellation. A separate pressure-completed.txt marker is required by CI.
Ordinary Windows swift test runs skip this suite unless the fixture environment
is present. CI still requires both completion markers. The toolchain selector
now covers Swift 6.1–6.4, matching SwiftCross's curl 8.9.1 matrix; CI evidence
currently covers 6.4.2, not separate runs on 6.1–6.3.
