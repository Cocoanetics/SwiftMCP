//
//  WindowsURLSessionLostReplyDiagnostics.swift
//
//  Diagnosis for #471, not to be merged: how often does `URLSession` alone crash on
//  Windows, or lose a reply, depending on how requests are spread over its sessions?
//
//  The control: do replies still get lost when a new read registration that finds a reply
//  waiting is told so? Only that differs between the settings "hooks" and "redelivered".
//

#if Server
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing

#if os(Windows)

/// Runs the workload in processes of its own and reports what became of them.
///
/// A crash of such a process is a measurement, not a failure of this test. The test fails only when
/// the measurement is incomplete, so a passing run says nothing about a cure.
@Suite("URLSession lost reply diagnostics")
struct WindowsURLSessionLostReplyDiagnostics {
    /// Names the setting in a child process. A process that has it only runs the workload.
    private static let childVariable = "SWIFTMCP_LOST_REPLY_SETTING"
    private static let runsPerSetting = 30
    private static let secondsPerProcess: TimeInterval = 45
    /// Leave room for the rest of the unchanged Windows job.
    private static let secondsForAll: TimeInterval = 10 * 60

    @Test("Thirty processes per setting, two at a time")
    func measure() async throws {
        let environment = ProcessInfo.processInfo.environment
        if let name = environment[Self.childVariable] {
            let setting = try #require(LostReplySetting.all.first { $0.name == name })
            await runAsChild(setting)
        }

        for key in ["ImageOS", "ImageVersion", "GITHUB_SHA", "GITHUB_RUN_ID", "GITHUB_RUN_ATTEMPT"] {
            lostReplyReport("\(key) \(environment[key] ?? "unknown")")
        }
        lostReplyReport("system \(ProcessInfo.processInfo.operatingSystemVersionString)")

        // The settings take turns, so a slow spell of the machine meets all of them.
        let queue = (0..<Self.runsPerSetting).flatMap { _ in LostReplySetting.all }
        let start = Date()
        let results = try await withThrowingTaskGroup(of: [LostReplyResult].self) { group in
            for worker in 0..<2 {
                group.addTask {
                    var results: [LostReplyResult] = []
                    for index in stride(from: worker, to: queue.count, by: 2)
                    where Date().timeIntervalSince(start) < Self.secondsForAll {
                        let result = try await runChild(queue[index], environment: environment)
                        // At once: another test may crash this process (#457) before the summary.
                        lostReplyReport("process \(index) \(result.line)")
                        for event in result.trace { lostReplyReport("process \(index)   \(event)") }
                        results.append(result)
                    }
                    return results
                }
            }
            return try await group.reduce(into: []) { $0 += $1 }
        }

        for setting in LostReplySetting.all {
            let own = results.filter { $0.setting == setting.name }
            lostReplyReport(LostReplyResult.summary(of: own, setting: setting.name))
            #expect(own.count == Self.runsPerSetting, "\(setting.name): too few processes")
            let started = own.filter(\.didStart).count
            #expect(started == own.count, "\(setting.name): a process never ran the workload")
        }
        lostReplyReport("took \(Int(Date().timeIntervalSince(start))) s")
    }

    /// Runs the workload and ends the process.
    private func runAsChild(_ setting: LostReplySetting) async -> Never {
        lostReplyReport("started \(setting.name)")
        if LostReplySocketLog.install(redelivers: setting.redelivers) { lostReplyReport("instrumented") }
        LostReplyMonitor.start()
        let port = startLostReplyServer()
        let workload = LostReplyWorkload(setting: setting, port: port)
        // It owns the kept sessions, so it is never released: they stay until the process has ended.
        _ = Unmanaged.passRetained(workload)
        let summary = await workload.run()
        LostReplyMonitor.report()
        LostReplySocketLog.shared.reportRegistrations()
        lostReplyReport("finished \(summary)")
        // As in the earlier measurements: sockets of ended sessions are closed on other threads.
        try? await Task.sleep(nanoseconds: 500_000_000)
        exit(0)
    }

    private func runChild(
        _ setting: LostReplySetting,
        environment: [String: String]
    ) async throws -> LostReplyResult {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).txt")
        _ = FileManager.default.createFile(atPath: file.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: file) }
        let output = try FileHandle(forWritingTo: file)

        let process = Process()
        process.executableURL = Bundle.main.executableURL
        process.arguments = ["--testing-library", "swift-testing", "--filter", "\(Self.self)"]
        // The exit code tells a crash; a crash report takes seconds and has no symbols here.
        process.environment = environment.merging([
            Self.childVariable: setting.name, "SWIFT_BACKTRACE": "enable=no"
        ]) { _, new in new }
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let start = Date()
        var timedOut = false
        while process.isRunning {
            if !timedOut, Date().timeIntervalSince(start) > Self.secondsPerProcess {
                timedOut = true
                process.terminate()
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try output.close()
        return LostReplyResult(
            setting: setting.name,
            status: process.terminationStatus,
            timedOut: timedOut,
            output: String(bytes: try Data(contentsOf: file), encoding: .utf8) ?? ""
        )
    }
}

#endif

/// Written at once, because the process may crash at any moment.
func lostReplyReport(_ line: String) {
    FileHandle.standardOutput.write(Data("LOSTREPLY \(line)\n".utf8))
}

/// How each worker spreads its ten requests over sessions.
struct LostReplySetting: Sendable {
    let name: String
    /// 0 is no limit for libcurl.
    let connectionsPerHost: Int
    /// Requests at once per session; each thread has one session per entry.
    let requestsPerSession: [Int]
    /// Whether the thread invalidates its sessions after its last request. Otherwise they stay,
    /// valid, until the process ends, as SwiftMCP's own sessions do.
    let invalidates: Bool
    /// Whether a new read registration is told about a reply that is already waiting.
    let redelivers: Bool

    static let all: [Self] = [false, true].flatMap { redelivers in
        let suffix = redelivers ? "redelivered" : "hooks"
        return [
            Self(name: "limit4-\(suffix)", connectionsPerHost: 4,
                 requestsPerSession: [10], invalidates: false, redelivers: redelivers),
            Self(name: "split442-\(suffix)", connectionsPerHost: 0,
                 requestsPerSession: [4, 4, 2], invalidates: false, redelivers: redelivers),
            Self(name: "unlimited-\(suffix)", connectionsPerHost: 0,
                 requestsPerSession: [10], invalidates: false, redelivers: redelivers)
        ]
    }
}

/// What became of one process.
struct LostReplyResult: Sendable {
    let setting: String
    let status: Int32
    let timedOut: Bool
    let output: String

    private var lines: [String] {
        output.split(whereSeparator: \.isNewline)
            .filter { $0.hasPrefix("LOSTREPLY ") }
            .map { String($0.dropFirst(10)) }
    }
    var didStart: Bool {
        lines.contains { $0.hasPrefix("started") }
            && (setting.hasSuffix("plain") || lines.contains("instrumented"))
    }
    private var didFinish: Bool { lines.contains { $0.hasPrefix("finished") } }
    private var crashed: Bool { !timedOut && status != 0 }
    private var lostReply: Bool { lines.contains("failed -1001") }
    private var otherFailure: Bool { lines.contains { $0.hasPrefix("failed") && $0 != "failed -1001" } }
    /// The latest events of the socket whose registration failed.
    var trace: [String] {
        lines.filter { $0.hasPrefix("TRACE") || $0.hasPrefix("LOST ") || $0.hasPrefix("MONITOR")
            || $0.hasPrefix("hooked") || $0.hasPrefix("REGISTRATIONS") }
    }
    /// Names and numbers of the REGISTRATIONS line. A process that crashed has none.
    private var registrations: [String: Int] {
        let line = lines.last { $0.hasPrefix("REGISTRATIONS ") } ?? ""
        let words = line.split(separator: " ").dropFirst().map(String.init)
        return Dictionary(uniqueKeysWithValues: stride(from: 0, to: words.count - 1, by: 2).compactMap { index in
            Int(words[index + 1]).map { (words[index], $0) }
        })
    }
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
            didStart ? nil : "never started"
        ].compactMap { $0 }
        return "\(setting): exit \(exit), answered \(answered) of 1600\(marks.map { ", " + $0 }.joined())"
    }

    static func summary(of results: [LostReplyResult], setting: String) -> String {
        func count(_ matches: (LostReplyResult) -> Bool) -> Int { results.filter(matches).count }
        let classes = results.flatMap(\.lines).filter { $0.hasPrefix("LOST ") }
        let counts = Dictionary(grouping: classes, by: { $0.components(separatedBy: "class=").last?
            .components(separatedBy: " serverReceived=").first ?? "unclassified" }).mapValues(\.count)
        let registrations = results.map(\.registrations).reduce(into: [:]) { $0.merge($1, uniquingKeysWith: +) }
            .sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")
        return "\(setting): processes started \(count(\.didStart)), finished \(count(\.didFinish))"
            + ", crashed \(count(\.crashed))"
            + ", of these before the last answer \(count { $0.crashed && !$0.didFinish })"
            + ", with lost replies \(count(\.lostReply)), with other failures \(count(\.otherFailure))"
            + ", timed out \(count(\.timedOut)), incomplete \(count { !$0.didFinish })"
            + ", lost replies \(results.reduce(0) { $0 + $1.lines.filter { $0.hasPrefix("LOST ") }.count })"
            + ", classifications \(counts)"
            + ", registrations [\(registrations)]"
            + ", exits [\(results.map(\.exit).joined(separator: " "))]"
            + ", answered of 1600 [\(results.map(\.answered).joined(separator: " "))]"
    }
}

@Suite("Lost reply measurement accounting")
struct LostReplyAccountingTests {
    @Test func separatesCrashTimeoutAndReplyLoss() {
        let completed = LostReplyResult(setting: "limit4-plain", status: 0, timedOut: false, output: """
        LOSTREPLY started limit4-plain
        LOSTREPLY LOST w0-r0-s0-q0 class=unclassified serverReceived=true serverSent=true
        LOSTREPLY failed -1001
        LOSTREPLY finished answered 1599 failed [-1001: 1] after 3.0 s
        """)
        let crashed = LostReplyResult(setting: "limit4-plain", status: -1, timedOut: false,
                                      output: "LOSTREPLY started limit4-plain")
        let timeout = LostReplyResult(setting: "limit4-plain", status: -1, timedOut: true,
                                      output: "LOSTREPLY started limit4-plain")
        let summary = LostReplyResult.summary(of: [completed, crashed, timeout], setting: "limit4-plain")
        #expect(summary.contains("processes started 3, finished 1, crashed 1"))
        #expect(summary.contains("timed out 1, incomplete 2, lost replies 1"))
        #expect(summary.contains("unclassified"))
        #expect(completed.trace.count == 1)
    }

    @Test(arguments: LostReplySetting.all.map(\.name))
    func missingHooksDoNotCountAsMeasurement(setting: String) {
        let result = LostReplyResult(setting: setting, status: 0, timedOut: false,
                                     output: "LOSTREPLY started \(setting)")
        #expect(!result.didStart)
    }

    @Test func addsUpRegistrationsOfFinishedProcesses() {
        let outputs = [
            "LOSTREPLY REGISTRATIONS withBytes 5 reportedByWinsock 1 redelivered 4 repliesReadLater 4",
            "LOSTREPLY REGISTRATIONS withBytes 2 reportedByWinsock 0 redelivered 2 repliesReadLater 1",
            "LOSTREPLY started limit4-redelivered"
        ]
        let results = outputs.map {
            LostReplyResult(setting: "limit4-redelivered", status: 0, timedOut: false, output: $0)
        }
        let summary = LostReplyResult.summary(of: results, setting: "limit4-redelivered")
        #expect(summary.contains(
            "registrations [redelivered 6, repliesReadLater 5, reportedByWinsock 1, withBytes 7]"
        ))
    }
}

#if os(Windows)
/// Eight threads, each twenty times ten requests at once, waiting for all ten before the next.
private final class LostReplyWorkload: @unchecked Sendable {
    private let setting: LostReplySetting
    private let url: URL
    private let lock = NSLock()
    private var kept: [URLSession] = []
    private var answered = 0
    private var failures: [Int: Int] = [:]

    init(setting: LostReplySetting, port: UInt16) {
        self.setting = setting
        url = URL(string: "http://127.0.0.1:\(port)/")!
    }

    func run() async -> String {
        let start = Date()
        await withCheckedContinuation { continuation in
            let all = DispatchGroup()
            for worker in 0..<8 {
                all.enter()
                Thread.detachNewThread {
                    self.runThread(worker)
                    all.leave()
                }
            }
            all.notify(queue: .global()) { continuation.resume() }
        }
        let seconds = String(format: "%.1f", Date().timeIntervalSince(start))
        return lock.withLock { "answered \(answered) failed \(failures) after \(seconds) s" }
    }

    private func runThread(_ worker: Int) {
        let sessions = setting.requestsPerSession.map { _ in
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 3
            configuration.httpMaximumConnectionsPerHost = setting.connectionsPerHost
            return URLSession(configuration: configuration)
        }
        for iteration in 0..<20 {
            let round = DispatchGroup()
            for (sessionIndex, pair) in zip(sessions, setting.requestsPerSession).enumerated() {
                let (session, count) = pair
                for requestIndex in 0..<count {
                    let identity = "w\(worker)-r\(iteration)-s\(sessionIndex)-q\(requestIndex)"
                    let requestURL = url.appendingPathComponent(identity)
                    round.enter()
                    session.dataTask(with: requestURL) { _, _, error in
                        if (error as NSError?)?.code == -1001 {
                            LostReplySocketLog.shared.lost(identity)
                            LostReplyMonitor.report()
                        }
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
            if failures[code] == nil { lostReplyReport("failed \(code)") }
            failures[code, default: 0] += 1
        }
    }
}

/// Same probes as #458: independent thread, cooperative pool and Dispatch global queue.
/// Only one outstanding probe per executor, so a stall cannot create a queue of probes.
private final class LostReplyMonitor: @unchecked Sendable {
    private static let shared = LostReplyMonitor()
    private let lock = NSLock()
    private var pending: Set<String> = []
    private var samples: [String: Int] = [:]
    private var maximum: [String: TimeInterval] = [:]

    static func start() {
        Thread.detachNewThread {
            while true {
                shared.probe("cooperative") { work in Task.detached { work() } }
                shared.probe("dispatch") { work in DispatchQueue.global().async(execute: work) }
                LostReplySocketLog.shared.probeUnread()
                Thread.sleep(forTimeInterval: 0.25)
            }
        }
    }

    private func probe(_ name: String, submit: (@escaping @Sendable () -> Void) -> Void) {
        guard lock.withLock({ pending.insert(name).inserted }) else { return }
        let start = ProcessInfo.processInfo.systemUptime
        submit {
            let delay = ProcessInfo.processInfo.systemUptime - start
            self.lock.withLock {
                self.pending.remove(name)
                self.samples[name, default: 0] += 1
                self.maximum[name] = max(self.maximum[name, default: 0], delay)
            }
            if delay > 1 { lostReplyReport("MONITOR \(name) delayed \(delay) s") }
        }
    }

    static func report() {
        let line = shared.lock.withLock {
            "samples \(shared.samples) maxSeconds \(shared.maximum) stillPending \(shared.pending)"
        }
        lostReplyReport("MONITOR \(line)")
    }
}
#endif

#endif
