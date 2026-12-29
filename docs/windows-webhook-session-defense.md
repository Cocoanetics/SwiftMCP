# Windows webhook origin sessions (#494)

Windows Swift 6.4 builds bind each serial webhook URLSession to a normalized
scheme, host and effective port. Paths, credentials, query strings and webhook
secrets are not pool keys. Cookies, credential storage, caches, redirects,
head-only delivery, bounded callback responses and the existing wall-clock
cancellation path remain unchanged. MCPWebhookTransport stays replaceable.
There are no dependencies or changes to the Server trait boundary, MCP calls,
#471's lost-reply handling or #474's server selector.

At most 64 sessions are live, including busy and retiring sessions. Admission
at capacity returns URLError.resourceUnavailable before creating a task or
sending a POST. It does not queue or replay a POST. At capacity an idle session
is selected for retirement; the rejected call is still rejected. The next
independent delivery may use the freed capacity. Normal completions retain at
most 16 idle sessions, retiring the least recently used idle sessions to leave concurrency
headroom. Busy sessions are never selected for retirement. Origin binding is
permanent; a replacement is a new session, never a reassignment.

The delegate queue is explicitly serial. Release is enqueued behind the final
task callback, including cancellations, head-only and bounded-body completion.
Invalidation uses finishTasksAndInvalidate only after that release. A retiring
session occupies its slot until an operation behind didBecomeInvalid removes
it. A caller returning early does not free capacity. This is completion-driven
idle retirement; there is no background timer or age-based expiration.

The selector is deliberately limited to Windows Swift >=6.4 and <6.5, the
repository's affected curl 8.9.1 toolchain line. Apple and other platforms keep
their existing transport behavior. Do not extend the selector by compiler
version alone: newer curl versions have a separate pooled-TLS teardown abort
(swift-corelibs-foundation #5203). The process-lifetime sessions elsewhere
remain necessary until that fault is resolved.

## Verification and adoption

WebhookOriginSessionPoolTests deterministically covers normalized origin keys,
128 concurrent admissions against the 64 cap, rejection while all sessions are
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
thumbprint before adding current-user trust, and exports SSL_CERT_FILE only to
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
