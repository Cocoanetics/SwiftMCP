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

/// Runs the workload in processes of its own and reports what became of them.
///
/// A crash of such a process is a measurement, not a failure of this test. The test fails only when
/// the measurement is incomplete, so a passing run says nothing about a cure.
@Suite("URLSession close order diagnostics")
struct WindowsURLSessionCloseOrderDiagnostics {
    /// Names the setting in a child process. A process that has it only runs the workload.
    private static let childVariable = "SWIFTMCP_CLOSE_ORDER_SETTING"
    private static let runsPerSetting = 30
    private static let secondsPerProcess: TimeInterval = 60
    /// The job ends after 45 minutes, and about 25 are gone before this test.
    private static let secondsForAll: TimeInterval = 13 * 60

    @Test("Thirty processes per setting, two at a time")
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

        // The settings take turns, so a slow spell of the machine meets all of them.
        let queue = (0..<Self.runsPerSetting).flatMap { _ in CloseOrderSetting.all }
        let start = Date()
        let results = try await withThrowingTaskGroup(of: [CloseOrderResult].self) { group in
            for worker in 0..<2 {
                group.addTask {
                    var results: [CloseOrderResult] = []
                    for index in stride(from: worker, to: queue.count, by: 2)
                    where Date().timeIntervalSince(start) < Self.secondsForAll {
                        let result = try await runChild(queue[index], environment: environment)
                        // At once: another test may crash this process (#457) before the summary.
                        report("process \(index) \(result.line)")
                        for event in result.trace { report("process \(index)   \(event)") }
                        results.append(result)
                    }
                    return results
                }
            }
            return try await group.reduce(into: []) { $0 += $1 }
        }

        for setting in CloseOrderSetting.all {
            let own = results.filter { $0.setting == setting.name }
            report(CloseOrderResult.summary(of: own, setting: setting.name))
            #expect(own.count == Self.runsPerSetting, "\(setting.name): too few processes")
            let started = own.filter(\.didStart).count
            #expect(started == own.count, "\(setting.name): a process never ran the workload")
        }
        report("took \(Int(Date().timeIntervalSince(start))) s")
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
        return CloseOrderResult(
            setting: setting.name,
            status: process.terminationStatus,
            timedOut: timedOut,
            output: String(bytes: try Data(contentsOf: file), encoding: .utf8) ?? ""
        )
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
