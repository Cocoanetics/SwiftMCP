# FoundationNetworking upstream report draft

Retained from the [report posted on #465](https://github.com/Cocoanetics/SwiftMCP/issues/465#issuecomment-8170884043).
This is a draft for maintainer review; it has not been posted upstream.

## HTTPS results and disposition: prepare upstream report text

Per the answered scope decision, the disposition is **upstream report text for maintainer review**, with webhook production behavior unchanged. No upstream post, production mitigation, merge or issue closure has been made. #482 remains a non-merging measurement PR with auto-merge off.

The completed [HTTPS Windows job 162162704277](https://github.com/Cocoanetics/SwiftMCP/actions/runs/52422802131/job/162162704277) tested head **e58a7765604370aa61d0dd785559f9216a288f08**, Actions merge ref **34648321f6aa1554bc26b4c4b817cee7c10959a5**. Its measurements completed: **120 clean processes and 72,000 successful requests**, with every request recorded by the receivers. Its separate event-stream cleanup failure is tracked in **#486**, whose tests are unchanged here.

### Draft upstream report — not posted upstream

**Proposed title:** Windows Swift 6.4.2: FoundationNetworking can close a socket before Dispatch unregisters it (WSAENOTSOCK / dispatch.dll trap)

We have historical Windows traces of a socket closed by FoundationNetworking before Dispatch finishes unregistering it. We request investigation of the socket lifetime assumption, rather than asserting that all current webhook workloads reproduce a crash.

**Historical evidence and provenance**

- The original SwiftMCP #465 description records a URLSession-only program crashing in **10/30** processes with no per-host connection limit and **14/30** with the default limit. These are historical figures, not rerun or attributed to the reduction below.
- The [hooked trace job 161360716055, run 51874259289](https://github.com/Cocoanetics/SwiftMCP/actions/runs/51874259289/job/161360716055) separately reports **“CRASHED 10 of 40, 10 of them before the last answer”**. That is a different sample; it must not be relabeled 10/30.
- One recorded socket history, shown here in chronological order, is:

```text
socket 1200
602770.716 ms thread 5940 select   events 33 result 0     dispatch.dll+0x1beba
602770.949 ms thread 4648 close    events 0  result 0     FoundationNetworking.dll+0x4a5d5
602771.082 ms thread 5940 unselect events 0  result 10038 dispatch.dll+0x1c13e
```

The recorded close precedes the failed unregister by **0.133 ms**. Error 10038 is WSAENOTSOCK. This is the historical instrumented trace, not new tracing performed by the webhook harness. The original main failure had an illegal-instruction banner and SDK frames in dispatch.dll; the link to the trace rests on module/trap/error signature, not symbolized stack identity. Hooking can affect timing.

The earlier diagnosis linked swiftlang/swift-corelibs-foundation#4791. The source reviewed for 6.4.2 includes a close callback and cancellation-reference mechanism that assumes curl unregisters before requesting closure. We are asking whether that assumption remains valid for all bundled-curl paths, not claiming a new regression in that older fix.

**Current Windows webhook measurements, including negative evidence**

All use the unchanged real URLSessionWebhookTransport, 600 POSTs/process, 60 rounds of ten operations, immediate-answer loopback receivers ignoring Connection: close, one-second request deadlines and 45-second process deadlines. Bounded collection uses 4096 bytes; mixed means five head-only and five bounded operations per round. Swift 6.4.2, x86_64, image windows-2025-vs2026 / 20261213.340.1, OS build 26100; SwiftCross 1.5.0 resolved to 126c4e7773c20b1310a7a1c53666b33227f15265.

| Protocol / setting | Processes / clean exits | Dispatch traps | Process deadlines / incomplete / other abnormal | Successful responses / attempts | Request -1001s | Other request errors | Receiver requests |
|---|---:|---:|---|---:|---:|---:|---:|
| HTTP, 7 origins, mixed | 30 / 30 | 0 | 0 / 0 / 0 | 17,999 / 18,000 | 1 | 0 | 18,000 |
| HTTP, 8 origins, bounded | 90 / 90 | 0 | 0 / 0 / 0 | 53,568 / 54,000 | 432 | 0 | 53,568 |
| HTTPS, 8 origins, bounded | 90 / 90 | 0 | 0 / 0 / 0 | 54,000 / 54,000 | 0 | 0 | 54,000 |
| HTTPS, 7 origins, mixed | 30 / 30 | 0 | 0 / 0 / 0 | 18,000 / 18,000 | 0 | 0 | 18,000 |

HTTP request-timeout rates are separately **0.0056%** and **0.80%**; the latter occurred in eight processes. HTTPS observed request-timeout rates are **0/54,000** and **0/18,000**. A request timeout alone is not proof of a lost reply. There are no incomplete processes to add to these totals. These are different settings, not before/after mitigation samples.

HTTP sources: [baseline job](https://github.com/Cocoanetics/SwiftMCP/actions/runs/52403414002/job/162097347440), [fallback job](https://github.com/Cocoanetics/SwiftMCP/actions/runs/52408088817/job/162140272081). HTTPS source is the job linked above. That job remains red because of #486 despite the completed measurement; no ordinary test failure was skipped or concealed.

The HTTPS certificate-trust gate returned 200 with certificate checks enabled and a revocation-list fetch recorded. The 8-origin group recorded **41,545** handshakes; the 7-origin group **12,676**. All **54,221** measured handshakes reported TLS 1.3, with zero handshake errors and zero resumed sessions. The trust-gate handshake is separate from those workload totals.

**Minimal Foundation-only reduction for upstream verification**

This removes SwiftMCP, SwiftCross, Swift Testing and the socket hooks. It follows the historical eight-worker workload: each worker owns one session and makes sixty rounds of ten data tasks. The exact reduction and correctly framed receiver have **not** been run or compiled on Windows; the historical crash rates above must not be claimed for them.

Save as `URLSessionCloseProbe.swift`:

```swift
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

final class Probe: @unchecked Sendable {
    let url: URL
    let limit: Int?
    let invalidate: Bool
    private let lock = NSLock()
    private var successes = 0
    private var errors: [Int: Int] = [:]
    private var kept: [URLSession] = []

    init(url: URL, limit: Int?, invalidate: Bool) {
        self.url = url
        self.limit = limit
        self.invalidate = invalidate
    }

    func run() {
        let workers = DispatchGroup()
        for _ in 0..<8 {
            workers.enter()
            Thread.detachNewThread { [self] in
                let config = URLSessionConfiguration.ephemeral
                config.timeoutIntervalForRequest = 6
                if let limit { config.httpMaximumConnectionsPerHost = limit }
                let session = URLSession(configuration: config)
                for _ in 0..<60 {
                    let round = DispatchGroup()
                    for _ in 0..<10 {
                        round.enter()
                        session.dataTask(with: url) { [self] _, _, error in
                            lock.withLock {
                                if let error {
                                    errors[(error as NSError).code, default: 0] += 1
                                } else {
                                    successes += 1
                                }
                            }
                            round.leave()
                        }.resume()
                    }
                    round.wait()
                }
                if invalidate { session.finishTasksAndInvalidate() }
                lock.withLock { kept.append(session) }
                workers.leave()
            }
        }
        workers.wait()
        lock.withLock { print("attempted=4800 successes=\(successes) errors=\(errors)") }
        Thread.sleep(forTimeInterval: 0.5)
    }
}

@main struct Main {
    static func main() {
        let args = CommandLine.arguments
        guard args.count == 4, let url = URL(string: args[1]),
              args[2] == "default" || Int(args[2]) != nil,
              ["keep", "invalidate"].contains(args[3]) else {
            print("Usage: probe URL default|0|4|6 keep|invalidate")
            return
        }
        let probe = Probe(url: url, limit: Int(args[2]), invalidate: args[3] == "invalidate")
        // Keep sessions alive until process exit, including the half-second tail.
        _ = Unmanaged.passRetained(probe)
        probe.run()
    }
}
```

For a correctly framed persistent receiver, save the standalone Python standard-library helper from [this exact revision](https://github.com/Cocoanetics/SwiftMCP/blob/e58a7765604370aa61d0dd785559f9216a288f08/docs/diagnostics/webhook-tls-receivers.py), then run:

```text
python -I webhook-tls-receivers.py receivers 1
```

Leave its terminal/stdin open. It prints `READY <port>`; use that port in the URL. This mode is plain HTTP and does not create or trust a CA. It frames complete Content-Length requests, retains surplus bytes and finishes writes; it supports the GETs made by the reduction. Type `stats` to see server counts and `quit` to stop it.

Compile and run the reduction, with outputs placed outside a source checkout:

```text
swiftc -swift-version 6 -parse-as-library URLSessionCloseProbe.swift -o URLSessionCloseProbe.exe
URLSessionCloseProbe.exe http://127.0.0.1:<port>/ default invalidate
URLSessionCloseProbe.exe http://127.0.0.1:<port>/ 0 invalidate
URLSessionCloseProbe.exe http://127.0.0.1:<port>/ default keep
URLSessionCloseProbe.exe http://127.0.0.1:<port>/ 0 keep
```

Run each setting in at least 30 independent Windows processes with a separately enforced process deadline. Keep crashes, deadline kills, request errors and missing completion lines separate, and record the actual SDK/curl versions. Each completed process should report 4,800 outcomes. This is a proposed upstream verification matrix, **not an execution claim or a completed comparison**.

Local verification of the reduction this turn: compiled with Swift 6 language mode on macOS, with no compiler warnings; one default-limit/invalidate process and one default-limit/keep process each completed 4,800 requests without request errors (9,600 server records total). A separate no-limit/invalidate attempt hit its 30-second process deadline on native macOS; its cause was not established and it is not Windows evidence. No Windows crash rate or successful no-limit smoke check is claimed for this reduction. The original historical receiver answered per read; the framed receiver here is a deliberate correction, another reason not to transfer historical rates.

**Additional curl-only evidence**

The retained [framed curl 8.9.1 probe and report](https://github.com/Cocoanetics/SwiftMCP/blob/e58a7765604370aa61d0dd785559f9216a288f08/docs/webhook-connection-measurement.md) observed an early close while still watched in 30/30 immediate seven-origin processes versus 0/30 with one origin and 0/30 with four, with 18,000 replies and zero request errors per setting. Delayed responses changed the outcome in earlier samples. These are macOS curl socket-watch measurements, **not Windows Dispatch crashes**.

**Limits and requested upstream investigation**

We did not reproduce a crash in the current webhook measurements. They do not prove safety of all serial sessions or establish a mitigation's benefit. HTTPS receivers run in a separate Python process, whereas the HTTP receivers ran inside the measured process; changes cannot be attributed to TLS alone. TLS 1.2, session resumption, HTTP/2, public certificates, real networks, arbitrary receivers and session-retirement stress are unmeasured. The current harness does not trace close/removal ordering. Please review the historical close/unregister sequence and evaluate the Foundation-only reduction on the affected Windows SDK before making a regression or fix claim.

### Disposition

The selected disposition is **maintainer-reviewed upstream report preparation**, not preventive production implementation. The draft above is provided in #465 as requested; a maintainer decides whether and what to post upstream. Keep #465 open and #482 non-merging with auto-merge off. #486 owns the separate event-stream failure; #471 owns request-timeout/lost-reply investigation. No further scope decision is requested here.

