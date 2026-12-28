//
//  WindowsURLSessionCloseOrderDiagnostics.swift
//  SwiftMCP
//
//  Diagnosis for #465, not to be merged: how often does `URLSession` alone crash on
//  Windows, or lose a reply, depending on how requests are spread over its sessions?
//

#if os(Windows) && Server
import Foundation
import FoundationNetworking
import Testing

/// Runs two existing tests in processes of their own, with and without the workload of the earlier
/// measurement beside them, because both failed once while that ran.
///
/// Their failures there are measurements, not failures of this test: it fails only when the comparison
/// is incomplete. The suite itself still runs both tests as always.
@Suite("URLSession close order diagnostics")
struct WindowsURLSessionCloseOrderDiagnostics {
    /// Names the setting in a child process. A process that has it only runs the workload.
    private static let childVariable = "SWIFTMCP_CLOSE_ORDER_SETTING"
    private static let existingTests = "tricklingIssuer|undeliverableBroadcastIsCounted"
    private static let runsPerCondition = 30
    private static let secondsPerProcess: TimeInterval = 60
    /// The job ends after 45 minutes, and about 25 are gone before this test.
    private static let secondsForAll: TimeInterval = 13 * 60

    @Test("Two existing tests, thirty times with and without the earlier measurement as load")
    func measure() async throws {
        let environment = ProcessInfo.processInfo.environment
        if let name = environment[Self.childVariable] {
            let setting = try #require(CloseOrderSetting.all.first { $0.name == name })
            await runAsChild(setting)
        }

        for key in ["ImageOS", "ImageVersion", "GITHUB_SHA", "GITHUB_RUN_ID", "GITHUB_RUN_ATTEMPT"] {
            report("\(key) \(environment[key] ?? "unknown")")
        }
        report("system \(ProcessInfo.processInfo.operatingSystemVersionString)")

        // Blocks take turns. The first one is loaded, because the rest of the suite still runs then.
        let start = Date()
        var runs: [ExistingTestsRun] = []
        for block in 0..<6 {
            let isLoaded = block.isMultiple(of: 2)
            let load = isLoaded ? (0..<2).map { worker in Task { await keepLoading(from: worker, environment) } } : []
            for _ in 0..<Self.runsPerCondition / 3 where Date().timeIntervalSince(start) < Self.secondsForAll {
                let process = try await launch(filter: Self.existingTests, environment: environment, limit: 150)
                let run = ExistingTestsRun(isLoaded: isLoaded, process: process)
                report("run \(runs.count) \(run.line)")
                runs.append(run)
            }
            load.forEach { $0.cancel() }
            for task in load { report("load processes in block \(block): \(await task.value)") }
        }
        for isLoaded in [true, false] {
            let own = runs.filter { $0.isLoaded == isLoaded }
            report(ExistingTestsRun.summary(of: own, isLoaded: isLoaded))
            #expect(own.count == Self.runsPerCondition, "Too few runs, loaded: \(isLoaded)")
        }
        report("took \(Int(Date().timeIntervalSince(start))) s")
    }

    /// Starts one process of the earlier measurement after the other until the task is cancelled.
    private func keepLoading(from first: Int, _ environment: [String: String]) async -> Int {
        var count = 0
        while !Task.isCancelled {
            let setting = CloseOrderSetting.all[(first + 2 * count) % CloseOrderSetting.all.count]
            // Not cancelled itself, so the process is always waited for.
            let run = Task.detached { try await runChild(setting, environment: environment) }
            guard (try? await run.value) != nil else { break }
            count += 1
        }
        return count
    }

    /// Runs the workload and ends the process.
    private func runAsChild(_ setting: CloseOrderSetting) async -> Never {
        SocketOrderLog.install()
        report("started \(setting.name)")
        let port = startCloseOrderServer()
        let workload = CloseOrderWorkload(setting: setting, port: port)
        // It owns the kept sessions, so it is never released: they stay until the process has ended.
        _ = Unmanaged.passRetained(workload)
        let summary = await workload.run()
        report("finished \(summary)")
        // As in the earlier measurements: sockets of ended sessions are closed on other threads.
        try? await Task.sleep(nanoseconds: 500_000_000)
        exit(0)
    }

    private func runChild(
        _ setting: CloseOrderSetting,
        environment: [String: String]
    ) async throws -> CloseOrderResult {
        let run = try await launch(
            filter: "\(Self.self)",
            environment: environment.merging([Self.childVariable: setting.name]) { _, new in new },
            limit: Self.secondsPerProcess
        )
        return CloseOrderResult(
            setting: setting.name, status: run.status, timedOut: run.timedOut, output: run.output
        )
    }

    /// Runs the tests that match `filter` in a process of their own.
    private func launch(
        filter: String,
        environment: [String: String],
        limit: TimeInterval
    ) async throws -> ProcessRun {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).txt")
        _ = FileManager.default.createFile(atPath: file.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: file) }
        let output = try FileHandle(forWritingTo: file)

        let process = Process()
        process.executableURL = Bundle.main.executableURL
        process.arguments = ["--testing-library", "swift-testing", "--filter", filter]
        // The exit code tells a crash; a crash report takes seconds and has no symbols here.
        process.environment = environment.merging(["SWIFT_BACKTRACE": "enable=no"]) { _, new in new }
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let start = Date()
        var timedOut = false
        while process.isRunning {
            if !timedOut, Date().timeIntervalSince(start) > limit {
                timedOut = true
                process.terminate()
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try output.close()
        return ProcessRun(
            status: process.terminationStatus,
            timedOut: timedOut,
            output: String(bytes: try Data(contentsOf: file), encoding: .utf8) ?? "",
            seconds: Date().timeIntervalSince(start)
        )
    }
}

/// How a process ended, and what it wrote.
struct ProcessRun: Sendable {
    let status: Int32
    let timedOut: Bool
    let output: String
    let seconds: TimeInterval
}

/// One process that ran the two existing tests, unchanged.
struct ExistingTestsRun: Sendable {
    let isLoaded: Bool
    let process: ProcessRun

    private var lines: [Substring] { process.output.split(whereSeparator: \.isNewline) }

    /// "passed 0.5", "failed 31.0", or "no result".
    private func outcome(of name: String) -> String {
        let end = lines.first {
            $0.contains(name) && !$0.contains("Suite")
                && ($0.contains(" passed after ") || $0.contains(" failed after "))
        }
        guard let end, let range = end.range(of: " after ") else { return "no result" }
        let time = end[range.upperBound...].prefix { $0 != " " }
        return (end.contains(" passed after ") ? "passed " : "failed ") + time
    }

    private var trickling: String { outcome(of: "trickles its document is cut off") }
    private var undeliverable: String { outcome(of: "Undeliverable broadcasts are counted") }
    /// The places that recorded an issue, such as `File.swift:58:13`.
    private var issues: [String] {
        lines.compactMap { line in
            line.range(of: "recorded an issue at ").map { String(line[$0.upperBound...].prefix { $0 != " " }) }
        }
    }

    var line: String {
        "\(isLoaded ? "loaded" : "alone"): tricklingIssuer \(trickling)"
            + ", undeliverableBroadcastIsCounted \(undeliverable)"
            + ", exit \(process.timedOut ? "timeout" : String(UInt32(bitPattern: process.status), radix: 16))"
            + ", \(Int(process.seconds)) s, issues [\(issues.joined(separator: " "))]"
    }

    static func summary(of runs: [ExistingTestsRun], isLoaded: Bool) -> String {
        func counts(_ outcome: (ExistingTestsRun) -> String) -> String {
            let outcomes = runs.map(outcome)
            return "failed \(outcomes.filter { $0.hasPrefix("failed") }.count)"
                + ", without result \(outcomes.filter { $0 == "no result" }.count) of \(runs.count)"
        }
        return "\(isLoaded ? "loaded" : "alone"): tricklingIssuer \(counts(\.trickling))"
            + "; undeliverableBroadcastIsCounted \(counts(\.undeliverable))"
    }
}

/// Written at once, because the process may crash at any moment.
func report(_ line: String) {
    FileHandle.standardOutput.write(Data("CLOSEORDER \(line)\n".utf8))
}

/// How the ten requests that each of eight threads has open at once are spread over sessions.
struct CloseOrderSetting: Sendable {
    let name: String
    /// 0 is no limit for libcurl.
    let connectionsPerHost: Int
    /// Requests at once per session; each thread has one session per entry.
    let requestsPerSession: [Int]
    /// Whether the thread invalidates its sessions after its last request. Otherwise they stay,
    /// valid, until the process ends, as SwiftMCP's own sessions do.
    let invalidates: Bool

    static let all = [
        // The program that crashed in 10 and 6 of 30 processes on 26 and 27 December.
        Self(name: "unlimited-invalidated", connectionsPerHost: 0, requestsPerSession: [10], invalidates: true),
        Self(name: "unlimited-kept", connectionsPerHost: 0, requestsPerSession: [10], invalidates: false),
        Self(name: "limit4-kept", connectionsPerHost: 4, requestsPerSession: [10], invalidates: false),
        Self(name: "split442-kept", connectionsPerHost: 0, requestsPerSession: [4, 4, 2], invalidates: false)
    ]
}

/// What became of one process.
struct CloseOrderResult: Sendable {
    let setting: String
    let status: Int32
    let timedOut: Bool
    let output: String

    private var lines: [String] {
        output.split(whereSeparator: \.isNewline)
            .filter { $0.hasPrefix("CLOSEORDER ") }
            .map { String($0.dropFirst(11)) }
    }
    var didStart: Bool { lines.contains { $0.hasPrefix("started") } }
    private var didFinish: Bool { lines.contains { $0.hasPrefix("finished") } }
    private var crashed: Bool { !timedOut && status != 0 }
    private var lostReply: Bool { lines.contains("failed -1001") }
    private var otherFailure: Bool { lines.contains { $0.hasPrefix("failed") && $0 != "failed -1001" } }
    /// The close began after the registration and returned before anything else ran for the socket.
    private var closedEarly: Bool { lines.contains { $0.hasPrefix("EARLY") } }
    /// The close ran at the same time as a `WSAEventSelect`, so their order is unknown.
    private var closedOverlapping: Bool { lines.contains { $0.hasPrefix("OVERLAPPING") } }
    /// `WSAEventSelect` failed with 10038: the socket was closed before, whatever the hooks saw.
    private var foundSocketGone: Bool { lines.contains { $0.hasPrefix("GONE") } }
    /// The latest events of the socket whose registration failed.
    var trace: [String] { Array(lines.filter { $0.hasPrefix("HISTORY") }.prefix(6)) }
    private var exit: String { timedOut ? "timeout" : String(UInt32(bitPattern: status), radix: 16) }
    private var answered: String {
        lines.first { $0.hasPrefix("finished") }?.split(separator: " ").dropFirst(2).first.map(String.init) ?? "-"
    }

    /// Everything about this one process.
    var line: String {
        let marks = [
            crashed ? (didFinish ? "crashed after the last answer" : "crashed") : nil,
            lostReply ? "lost replies" : nil,
            otherFailure ? "other failures" : nil,
            closedEarly ? "closed a registered socket" : nil,
            closedOverlapping ? "closed during a registration call" : nil,
            foundSocketGone ? "registration call failed with 10038" : nil,
            didStart ? nil : "never started"
        ].compactMap { $0 }
        return "\(setting): exit \(exit), answered \(answered) of 4800\(marks.map { ", " + $0 }.joined())"
    }

    static func summary(of results: [CloseOrderResult], setting: String) -> String {
        func count(_ matches: (CloseOrderResult) -> Bool) -> Int { results.filter(matches).count }
        return "\(setting): processes \(results.count), crashed \(count(\.crashed))"
            + ", of these before the last answer \(count { $0.crashed && !$0.didFinish })"
            + ", with lost replies \(count(\.lostReply)), with other failures \(count(\.otherFailure))"
            + ", timed out \(count(\.timedOut)), incomplete \(count { !$0.didFinish })"
            + ", closed a registered socket \(count(\.closedEarly))"
            + ", closed during a registration call \(count(\.closedOverlapping))"
            + ", registration call failed with 10038 \(count(\.foundSocketGone))"
            + ", exits [\(results.map(\.exit).joined(separator: " "))]"
            + ", answered of 4800 [\(results.map(\.answered).joined(separator: " "))]"
    }
}

/// Eight threads, each sixty times ten requests at once, waiting for all ten before the next.
private final class CloseOrderWorkload: @unchecked Sendable {
    private let setting: CloseOrderSetting
    private let url: URL
    private let lock = NSLock()
    private var kept: [URLSession] = []
    private var answered = 0
    private var failures: [Int: Int] = [:]

    init(setting: CloseOrderSetting, port: UInt16) {
        self.setting = setting
        url = URL(string: "http://127.0.0.1:\(port)/")!
    }

    func run() async -> String {
        let start = Date()
        await withCheckedContinuation { continuation in
            let all = DispatchGroup()
            for _ in 0..<8 {
                all.enter()
                Thread.detachNewThread {
                    self.runThread()
                    all.leave()
                }
            }
            all.notify(queue: .global()) { continuation.resume() }
        }
        let seconds = String(format: "%.1f", Date().timeIntervalSince(start))
        return lock.withLock { "answered \(answered) failed \(failures) after \(seconds) s" }
    }

    private func runThread() {
        let sessions = setting.requestsPerSession.map { _ in
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 6
            configuration.httpMaximumConnectionsPerHost = setting.connectionsPerHost
            return URLSession(configuration: configuration)
        }
        for _ in 0..<60 {
            let round = DispatchGroup()
            for (session, count) in zip(sessions, setting.requestsPerSession) {
                for _ in 0..<count {
                    round.enter()
                    session.dataTask(with: url) { _, _, error in
                        self.record(error)
                        round.leave()
                    }.resume()
                }
            }
            round.wait()
        }
        if setting.invalidates {
            sessions.forEach { $0.finishTasksAndInvalidate() }
        } else {
            lock.withLock { kept += sessions }
        }
    }

    private func record(_ error: Error?) {
        lock.withLock {
            guard let error else {
                answered += 1
                return
            }
            let code = (error as NSError).code
            if failures[code] == nil { report("failed \(code)") }
            failures[code, default: 0] += 1
        }
    }
}
#endif
