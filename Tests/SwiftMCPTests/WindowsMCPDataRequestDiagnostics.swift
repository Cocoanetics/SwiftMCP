#if Client && (os(Windows) || os(macOS))
import Foundation
import Testing
import SwiftCross
@testable import SwiftMCP

/// Temporary measurements, never a regression assertion that Windows is safe.
/// The child selector and environment sentinel prevent recursive orchestration.
@Suite("Windows MCP data request diagnostics", .serialized, .timeLimit(.minutes(15)))
struct WindowsMCPDataRequestDiagnostics {
    private static let sentinel = "SWIFTMCP_DATA_DIAGNOSTIC_CHILD"

    @Test func clientWorkload() async throws {
        #if os(Windows)
        guard ProcessInfo.processInfo.environment[Self.sentinel] == "1" else { return }
        try await Self.workload(rounds: 60)
        #else
        // Compile and exercise the real client and framing code on the host too.
        try await Self.workload(rounds: 2)
        #endif
    }

    private static func workload(rounds: Int) async throws {
        log("MCPDATA START rounds=\(rounds) width=10 requestTimeout=3 resourceTimeout=6")
        let server = try WindowsMCPDataRequestTestServer()
        defer { server.stop() }
        let proxy = MCPServerProxy(config: .sse(config: MCPServerSseConfig(url: server.url)))
        await proxy.setDiagnosticEndpoint(server.url)
        var completed = 0
        var errors: [Int: Int] = [:]
        for round in 0..<rounds {
            await withTaskGroup(of: Int.self) { group in
                for index in 0..<10 {
                    group.addTask {
                        do {
                            if index.isMultiple(of: 2) {
                                try await proxy.ping()
                            } else {
                                try await proxy.sendNotification(.notification(method: "notifications/initialized"))
                            }
                            return 0
                        } catch { return (error as NSError).code }
                    }
                }
                for await code in group {
                    if code == 0 { completed += 1 } else { errors[code, default: 0] += 1 }
                }
            }
            log("MCPDATA progress round=\(round + 1) completed=\(completed) errors=\(errors)")
        }
        await proxy.disconnect()
        log("MCPDATA COMPLETE attempted=\(rounds * 10) completed=\(completed) "
              + "requestTimeouts=\(errors[-1001, default: 0]) otherErrors=\(errors.filter { $0.key != -1001 }) "
              + "errors=\(errors) serverRequests=\(server.requestCount)")
        #expect(completed + errors.values.reduce(0, +) == rounds * 10)
        #if !os(Windows)
        #expect(errors.isEmpty)
        #expect(server.requestCount == rounds * 10)
        #endif
    }

    private static func log(_ text: String) {
        // Bypass stdio buffering so the last completed round survives a trap.
        FileHandle.standardOutput.write(Data((text + "\n").utf8))
    }

    @Test func independentProcesses() async throws {
        guard ProcessInfo.processInfo.environment[Self.sentinel] == nil else { return }
        Self.log("MCPDATA environment=\(ProcessInfo.processInfo.operatingSystemVersionString)")
        #if Server
        Self.log("MCPDATA partition=default-server")
        #else
        Self.log("MCPDATA partition=client-openapi")
        #endif
        // One child at a time: finite process count, no pipe backpressure, a hard
        // per-child deadline, and no retry of any failed operation.
        var finished = 0
        var incomplete = 0
        var crashes = 0
        var deadlines = 0
        var otherExits = 0
        #if os(Windows)
        let processCount = 30
        #else
        let processCount = 1 // Verify the exact child selector and orchestration on the host.
        #endif
        for index in 0..<processCount {
            let outcome = try await Self.runChild()
            let text = outcome.text
            let timedOut = outcome.timedOut
            let complete = text.contains("MCPDATA COMPLETE")
            if complete { finished += 1 } else { incomplete += 1 }
            let exitCode = outcome.exitCode
            let crash = !timedOut && (exitCode == 0xc000001d || text.contains("Program crashed:"))
            if crash { crashes += 1 }
            if timedOut { deadlines += 1 }
            if !timedOut && exitCode != 0 && !crash { otherExits += 1 }
            #expect(text.contains("MCPDATA START"), "Child did not enter the workload")
            Self.log("MCPDATA child=\(index + 1) deadline=\(timedOut) complete=\(complete) "
                  + "exit=\(exitCode) reason=\(outcome.reason)")
            Self.log(text)
        }
        Self.log("MCPDATA SUMMARY started=\(processCount) complete=\(finished) incomplete=\(incomplete) "
                 + "crashes=\(crashes) deadlines=\(deadlines) otherExits=\(otherExits)")
        // Fail incomplete experiments visibly; abnormal exits remain evidence,
        // whose trap output must be inspected separately from request -1001s.
        #expect(deadlines == 0)
        #expect(otherExits == 0)
        #expect(finished + crashes == processCount)
    }

    private struct ChildOutcome {
        let text: String
        let exitCode: UInt32
        let reason: Int
        let timedOut: Bool
    }

    private static var childArguments: [String] {
        let selector = ["--filter", "WindowsMCPDataRequestDiagnostics/clientWorkload"]
        let arguments = CommandLine.arguments
        // Swift Build loads test bundles through swiftpm-testing-helper rather
        // than the executable runner generated by the native SwiftPM backend.
        if let index = arguments.firstIndex(of: "--test-bundle-path"), index + 1 < arguments.count {
            return ["--test-bundle-path", arguments[index + 1], "--testing-library", "swift-testing"] + selector
        }
        return ["--testing-library", "swift-testing"] + selector
    }

    private static func runChild() async throws -> ChildOutcome {
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-data-\(UUID().uuidString).log")
        guard FileManager.default.createFile(atPath: log.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let output = try FileHandle(forWritingTo: log)
        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        child.arguments = Self.childArguments
        var environment = ProcessInfo.processInfo.environment
        environment[Self.sentinel] = "1"
        child.environment = environment
        child.standardOutput = output
        child.standardError = output
        try child.run()
        defer {
            if child.isRunning { child.terminate(); child.waitUntilExit() }
            try? output.close()
            try? FileManager.default.removeItem(at: log)
        }
        let deadline = Date().addingTimeInterval(20)
        while child.isRunning && Date() < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let timedOut = child.isRunning
        if timedOut { child.terminate() }
        // terminate() on Windows terminates the process rather than sending
        // a catchable POSIX signal. Reap it before starting another child.
        child.waitUntilExit()
        try output.close()
        let text = try String(contentsOf: log, encoding: .utf8)
        return ChildOutcome(
            text: text, exitCode: UInt32(bitPattern: child.terminationStatus),
            reason: child.terminationReason.rawValue, timedOut: timedOut)
    }

}

private extension MCPServerProxy {
    func setDiagnosticEndpoint(_ url: URL) {
        // Exercise the legacy send/lifecycle data paths without an SSE receive
        // stream: this server returns each ping's answer in its POST body.
        endpointURL = url
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 3
        configuration.timeoutIntervalForResource = 6
        configuration.avoidWaitingForConnections()
        httpSession = MCPProxyHTTPSession(configuration: configuration)
    }
}
#endif
