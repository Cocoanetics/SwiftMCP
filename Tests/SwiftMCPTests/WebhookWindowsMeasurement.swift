// Temporary #465 measurement gate. No production workaround is enabled.
#if Server && (os(Windows) || os(macOS))
import Foundation
import SwiftCross
import Testing
@testable import SwiftMCP

@Suite("Webhook Windows measurement", .tags(.unit), .loopbackShared, .timeLimit(.minutes(60)))
struct WebhookWindowsMeasurement {
    private static let sentinel = "SWIFTMCP_465_WEBHOOK_CHILD"

    @Test("Measure unchanged webhook transport in independent processes")
    func measure() async throws {
        let environment = ProcessInfo.processInfo.environment
        if environment[Self.sentinel] == "baseline" {
            try await workload()
            return
        }
        #if os(Windows)
        let count = 30
        #else
        let count = 1 // Harness smoke check; native macOS sessions are not Windows evidence.
        #endif
        for key in ["GITHUB_SHA", "ImageOS", "ImageVersion", "GITHUB_RUN_ID"] {
            report("environment \(key)=\(environment[key] ?? "unknown")")
        }
        var clean = 0, traps = 0, deadlines = 0, incomplete = 0, abnormal = 0
        for index in 0..<count {
            let result = try await launch(environment: environment)
            clean += result.clean ? 1 : 0
            traps += result.dispatchTrap ? 1 : 0
            deadlines += result.deadline ? 1 : 0
            incomplete += result.complete ? 0 : 1
            abnormal += !result.clean && !result.deadline && !result.dispatchTrap ? 1 : 0
            report("process=\(index) exit=\(result.status) reason=\(result.reason)"
                + " deadline=\(result.deadline) dispatchTrap=\(result.dispatchTrap) complete=\(result.complete)")
            // Crashes, timeouts and incomplete work are measured outcomes, not safety assertions.
            #expect(result.started, "Child selector did not reach the workload")
            #expect(!result.output.contains("W465 problem"), "Response or harness invariant failed")
        }
        report("SUMMARY processes=\(count) clean=\(clean) dispatchTraps=\(traps)"
            + " deadlines=\(deadlines) incomplete=\(incomplete) otherAbnormal=\(abnormal)")
    }

    private struct Result {
        let status: Int32
        let reason: Int
        let deadline: Bool
        let output: String
        var started: Bool { output.contains("W465 started") }
        var complete: Bool { output.contains("W465 BODY_RESULTS") }
        var dispatchTrap: Bool {
            output.contains("Illegal instruction") && output.lowercased().contains("dispatch.dll")
        }
        var clean: Bool { status == 0 && !deadline && complete }
    }

    private func launch(environment: [String: String]) async throws -> Result {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("w465-\(UUID()).log")
        _ = FileManager.default.createFile(atPath: file.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: file) }
        let output = try FileHandle(forWritingTo: file)
        defer { try? output.close() }
        let process = Process()
        process.executableURL = Bundle.main.executableURL
        // Swift Build loads a test bundle through swiftpm-testing-helper on macOS.
        // Relaunching that helper without its bundle path silently runs no tests.
        let arguments = CommandLine.arguments
        if let index = arguments.firstIndex(of: "--test-bundle-path"), index + 1 < arguments.count {
            process.arguments = ["--test-bundle-path", arguments[index + 1],
                                 "--testing-library", "swift-testing", "--filter", "WebhookWindowsMeasurement"]
        } else {
            process.arguments = ["--testing-library", "swift-testing", "--filter", "WebhookWindowsMeasurement"]
        }
        process.environment = environment.merging([Self.sentinel: "baseline"]) { _, new in new }
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let start = ContinuousClock.now
        var deadline = false
        while process.isRunning {
            if !deadline && start.duration(to: .now) > .seconds(45) {
                deadline = true
                process.terminate()
            }
            // Reap the child even if the test task is cancelled.
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        process.waitUntilExit()
        let text = try #require(String(data: Data(contentsOf: file), encoding: .utf8))
        report("CHILD_OUTPUT_BEGIN\n\(text)\nW465 CHILD_OUTPUT_END")
        return Result(status: process.terminationStatus, reason: Int(process.terminationReason.rawValue),
                      deadline: deadline, output: text)
    }

    private struct Counts: Sendable {
        var success = 0
        var timeout = 0
        var other = 0
    }

    private func workload() async throws {
        let servers = try (0..<7).map { _ in try KeepAliveTestServer(ignoresClose: true) }
        defer { servers.forEach { $0.stop() } }
        report("started origins=7 rounds=60 senders=10 timeout=1 headOnly=5 boundedBody=5 TLS=false")
        let transport = URLSessionWebhookTransport()
        let counts = HTTPTransportBox(Counts())
        for round in 0..<60 {
            await withTaskGroup(of: Void.self) { group in
                for sender in 0..<10 {
                    group.addTask {
                        let port = servers[(sender + round * 3) % servers.count].port
                        let body = "\(sender)-\(round)"
                        do {
                            let url = URL(string: "http://127.0.0.1:\(port)/hook")!
                            let response: MCPWebhookResponse
                            if sender.isMultiple(of: 2) {
                                response = try await transport.post(
                                    url: url, headers: [:], body: Data(body.utf8), timeout: 1)
                            } else {
                                response = try await transport.post(
                                    url: url, headers: [:], body: Data(body.utf8), timeout: 1, maxResponseBytes: 4096)
                            }
                            let answer = response.body.flatMap { String(bytes: $0, encoding: .utf8) }
                            if response.statusCode != 200 || (!sender.isMultiple(of: 2)
                                && answer?.hasSuffix(":\(body)") != true) {
                                report("problem response sender=\(sender) round=\(round)")
                            }
                            counts.modify { $0.success += 1 }
                        } catch let error as URLError where error.code == .timedOut {
                            counts.modify { $0.timeout += 1 }
                            report("requestTimeout sender=\(sender) round=\(round) code=-1001")
                        } catch {
                            counts.modify { $0.other += 1 }
                            report("requestError sender=\(sender) round=\(round) error=\(error)")
                        }
                    }
                }
            }
            let value = counts.value
            report("progress round=\(round) success=\(value.success) timeout=\(value.timeout) other=\(value.other)"
                + " serverRequests=\(servers.reduce(0) { $0 + $1.requestCount })")
        }
        let value = counts.value
        report("BODY_RESULTS attempted=600 success=\(value.success) timeout=\(value.timeout) other=\(value.other)"
            + " serverRequests=\(servers.reduce(0) { $0 + $1.requestCount })"
            + " opened=\(servers.reduce(0) { $0 + $1.acceptedConnections })"
            + " active=\(servers.reduce(0) { $0 + $1.activeConnections })")
    }
}

private func report(_ text: String) {
    FileHandle.standardOutput.write(Data("W465 \(text)\n".utf8))
}
#endif
