# Windows user-info read recovery

The Windows Swift 6.4 URLSession lost-readiness fault remains a runtime issue
(#471). This defence does not repair Dispatch or establish that a newer runtime
has repaired it. It applies only to the internal OIDC `/userinfo` GET in Server
builds, on Windows toolchains older than 6.5. That scope follows SwiftCross 1.5's
Windows streaming pool and its retirement guarantees, not a claim that Dispatch
is fixed in 6.5. Apple and other platform call sites keep their existing behaviour.

The first attempt gets half the existing validation deadline to produce headers.
If no response is delivered by then, cancel the transfer and permit one new
attempt with only the original deadline's remainder. Headers or any body delivery
forbid recovery; a response that has started keeps the full original deadline.
Cancellation, network errors (including Foundation's own timeout), HTTP errors,
and decoding errors do not trigger recovery. There is no retry after expiry, and
no automatic retry for tools, forwarded OAuth requests, POSTs, token exchange,
webhooks or streamed requests. No credentials or response data are logged.

Each attempt creates an ephemeral configuration with a distinct zero-capacity
URLCache. SwiftCross 1.5 matches companions by cache identity as well as origin
and other settings; simply creating a URLSession would not guarantee isolation.
The distinct identity prevents reuse of an abandoned connection, including while
its cancellation is pending. SwiftCross retains its companion until completion
and a quiet period before retirement, preserving the separate curl crash defence.
No pooled session is invalidated underneath another request. Cookies and stored
credentials are disabled; the explicit bearer header is the only credential.
Redirects are returned without following, so recovery cannot replay another URL.
This costs transport setup per attempt and can duplicate an intentionally slow
read. It is not a general retry API or a reliable cure for Windows networking.

Deterministic tests inject monotonic time and attempt outcomes for retry counts,
deadlines, late success, partial responses, HTTP errors and cancellation. Loopback
tests also check actual TCP isolation and cancellation of a silent connection.
These tests validate the defence; they cannot validate a Dispatch runtime repair.

The independent baseline re-test uses the preserved #472 workload at head
`e115bc000c217d8e3614a3f41576835c7fd56a2e` (previously measured synthetic merge
`f931ed4953698d2586b5be3d89b2a11e855fadfc`). It runs 30 processes per setting,
1,600 requests each, limit four / split 4+4+2 / unlimited, with and without hooks.
Do not treat its green test status as proof of recovery: retain per-setting
losses, crashes, process timeouts, incomplete samples and unclassified cases.
The archived workload calls URLSession directly and does not exercise this
userinfo mitigation. Exact checkout, resolved dependencies and runtime belong
with each Windows job's evidence, not the current production PR's results.
