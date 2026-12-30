# Isolated Windows user-info reads without automatic recovery

The Windows Swift 6.4 URLSession lost-readiness fault remains an upstream runtime
issue (#471), which stays open. This mitigation does not repair Dispatch or prove
that a newer runtime fixes it. Only the internal buffered OIDC `/userinfo` GET in
Server builds on Windows toolchains older than 6.5 uses this isolated read path.
Apple and other platform call sites keep their existing behaviour. No NIO
dependency is added.

## One read, one original deadline

Per operator decision 3311B9D8-278F-4FCA-A73F-CDF448B2420C, automatic recovery is
disabled. Each call performs exactly one isolated, cancellable read through the
original validation deadline. `.infinity` starts no deadline timer. A response
that completes after half the budget still has the full original budget; a silent
connection or an unfinished body times out without replay. Redirects follow the proposed request as on the ordinary user-info path; the
entire chain shares the original deadline and the isolated configuration. Tools,
forwarded OAuth requests, POSTs, token exchange, webhooks and streams are outside
this helper. No credentials or response data are logged.

## Upstream prerequisite for recovery

Foundation 6.4.2 buffers a redirect's body before invoking the redirect delegate
on Windows and Linux. It suppresses redirect header and body delivery callbacks,
so neither a pending `bytes(for:delegate:)` nor a redirect delegate can establish
that no response headers have arrived. The earlier redirect-callback progress
guard did not protect this interval. A task's public response and byte counts do
not provide a reliable header signal for every response either.

See the pinned runtime's
[HTTPURLProtocol](https://github.com/swiftlang/swift-corelibs-foundation/blob/swift-6.4.2-RELEASE/Sources/FoundationNetworking/URLSession/HTTP/HTTPURLProtocol.swift)
and [NativeProtocol](https://github.com/swiftlang/swift-corelibs-foundation/blob/swift-6.4.2-RELEASE/Sources/FoundationNetworking/URLSession/NativeProtocol.swift).
Recovery requires an upstream signal exposing every response's headers before
body buffering, ordered against cancellation and deadline expiry. Until that is
available and verified on Windows, speculative replay remains disabled.

## Connection quarantine and verification

Each call creates an ephemeral configuration with a distinct zero-capacity
URLCache. SwiftCross 1.5 matches companions by cache identity as well as origin
and other settings; a new URLSession alone would not ensure isolation. No later
call can lease the cancelled companion, including while its cancellation is
pending. SwiftCross retains that companion through task completion and a quiet
retirement period, preserving the separate curl close-order workaround. No
pooled session is invalidated underneath another request. Cookies and stored
credentials are disabled; the explicit bearer header is the only credential.

Deterministic tests cover one-attempt results and errors, monotonic deadlines,
late success, invalid budgets, cancellation and unlimited validation. Loopback
tests cover fresh TCP connections, cancellation with finite and unlimited budgets,
connection quarantine after cancellation, silence through deadline expiry, and
redirect bodies completing after the former half-budget threshold or stalling
past the deadline. Redirect tests run on Windows, Linux and Darwin without hiding
platform-specific callback timing. These tests do not validate a runtime repair.

The independent baseline re-test uses the preserved #472 workload at head
`e115bc000c217d8e3614a3f41576835c7fd56a2e` (previously measured synthetic merge
`f931ed4953698d2586b5be3d89b2a11e855fadfc`). It runs 30 processes per setting,
1,600 requests each, limit four / split 4+4+2 / unlimited, with and without hooks.
Do not treat its green test status as proof of recovery: retain per-setting
losses, crashes, process timeouts, incomplete samples and unclassified cases.
The archived workload calls URLSession directly and does not exercise this
userinfo mitigation. Exact checkout, resolved dependencies and runtime belong
with each Windows job's evidence, not the current production PR's results.
