// Temporary #465 measurement gate. No production workaround is enabled.
#if Server && (os(Windows) || os(macOS))
import Foundation
import SwiftCross
import Testing
@testable import SwiftMCP

@Suite("Webhook Windows measurement", .tags(.unit), .loopbackShared, .timeLimit(.minutes(60)))
struct WebhookWindowsMeasurement {
    fileprivate static let settingKey = "SWIFTMCP_465_WEBHOOK_CHILD"
    fileprivate static let directoryKey = "SWIFTMCP_465_TLS_DIRECTORY"
    fileprivate static let pythonKey = "SWIFTMCP_465_PYTHON"

    /// The two workloads already measured over plain HTTP.
    fileprivate enum Setting: String {
        case eightBounded = "eight-bounded"
        case sevenMixed = "seven-mixed"

        var origins: Int { self == .eightBounded ? 8 : 7 }
        func isHeadOnly(sender: Int) -> Bool { self == .sevenMixed && sender.isMultiple(of: 2) }
    }

    @Test("Measure unchanged webhook transport over HTTPS in independent processes")
    func measure() async throws {
        let environment = ProcessInfo.processInfo.environment
        if let setting = environment[Self.settingKey].flatMap(Setting.init(rawValue:)) {
            try await WebhookMeasurementChild(setting: setting, environment: environment).run()
            return
        }
        for key in ["GITHUB_SHA", "ImageOS", "ImageVersion", "GITHUB_RUN_ID"] {
            report("environment \(key)=\(environment[key] ?? "unknown")")
        }
        let python = try #require(MeasurementHelper.findPython(environment), "No Python with ssl found")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("w465-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let authority = try MeasurementHelper(python: python, arguments: ["authority", directory.nativePath])
        defer { authority.stop() }
        report("python=\(python) authority: \(authority.greeting)")
        try #require(authority.greeting.hasPrefix("READY"))

        var childEnvironment = environment
        childEnvironment[Self.pythonKey] = python
        #if os(Windows)
        childEnvironment[Self.directoryKey] = directory.nativePath
        // Without a trusted certificate every request would fail, which measures nothing.
        try await requireTrust(python: python, directory: directory)
        // Leaves the job time to report before its own limit ends it.
        let end = ContinuousClock.now + .seconds(14 * 60)
        let plan: [(Setting, Int)] = [(.eightBounded, 90), (.sevenMixed, 30)]
        #else
        // Harness smoke check over plain HTTP: macOS doesn't trust the throwaway
        // authority, and its native sessions are not Windows evidence.
        let end = ContinuousClock.now + .seconds(120)
        let plan: [(Setting, Int)] = [(.eightBounded, 1), (.sevenMixed, 1)]
        #endif
        for (setting, count) in plan {
            try await measure(setting, count: count, until: end, environment: childEnvironment)
        }
        report("authority \(authority.ask("stats"))")
    }

    private func measure(
        _ setting: Setting, count: Int, until end: ContinuousClock.Instant, environment: [String: String]
    ) async throws {
        var launched = 0, clean = 0, traps = 0, deadlines = 0, incomplete = 0, abnormal = 0
        while launched < count, ContinuousClock.now < end {
            let result = try await launch(setting, environment: environment)
            clean += result.clean ? 1 : 0
            traps += result.dispatchTrap ? 1 : 0
            deadlines += result.deadline ? 1 : 0
            incomplete += result.complete ? 0 : 1
            abnormal += !result.clean && !result.deadline && !result.dispatchTrap ? 1 : 0
            report("process=\(launched) setting=\(setting.rawValue) exit=\(result.status) reason=\(result.reason)"
                + " deadline=\(result.deadline) dispatchTrap=\(result.dispatchTrap) complete=\(result.complete)")
            launched += 1
            // Crashes, timeouts and incomplete work are measured outcomes, not safety assertions.
            #expect(result.started, "Child selector did not reach the workload")
            #expect(!result.output.contains("W465 problem"), "Response or harness invariant failed")
        }
        report("SUMMARY setting=\(setting.rawValue) planned=\(count) processes=\(launched) clean=\(clean)"
            + " dispatchTraps=\(traps) deadlines=\(deadlines) incomplete=\(incomplete) otherAbnormal=\(abnormal)")
        #expect(launched == count, "Out of time: this setting is incomplete and not a result")
    }

    /// Sends one request through the real transport, and shows curl's view if that fails.
    /// Used on Windows only, but compiled everywhere.
    private func requireTrust(python: String, directory: URL) async throws {
        let receivers = try MeasurementHelper(python: python, arguments: ["receivers", "1", directory.nativePath])
        defer { receivers.stop() }
        let port = try #require(receivers.ports.first)
        let url = try #require(URL(string: "https://127.0.0.1:\(port)/hook"))
        do {
            let response = try await URLSessionWebhookTransport().post(
                url: url, headers: [:], body: Data("trust".utf8), timeout: 20, maxResponseBytes: 4096)
            report("trust status=\(response.statusCode) receiver: \(receivers.ask("stats"))")
            try #require(response.statusCode == 200)
        } catch {
            report("trust failed error=\(error) receiver: \(receivers.ask("stats"))")
            let curl = Process()
            curl.executableURL = URL(fileURLWithPath: "C:\\Windows\\System32\\curl.exe")
            curl.arguments = ["-v", "--max-time", "20", "-d", "trust", url.absoluteString]
            if (try? curl.run()) != nil { curl.waitUntilExit() }
            throw error
        }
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

    private func launch(_ setting: Setting, environment: [String: String]) async throws -> Result {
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
        process.environment = environment.merging([Self.settingKey: setting.rawValue]) { _, new in new }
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
}

/// The workload of one independent process: 600 POSTs through the real transport.
private struct WebhookMeasurementChild {
    let setting: WebhookWindowsMeasurement.Setting
    let environment: [String: String]

    private struct Counts: Sendable {
        var success = 0
        var timeout = 0
        var other = 0
    }

    func run() async throws {
        let python = try #require(environment[WebhookWindowsMeasurement.pythonKey])
        let directory = environment[WebhookWindowsMeasurement.directoryKey]
        let receivers = try MeasurementHelper(
            python: python, arguments: ["receivers", "\(setting.origins)"] + (directory.map { [$0] } ?? []))
        defer { receivers.stop() }
        let origins = receivers.ports.map { "\(directory == nil ? "http" : "https")://127.0.0.1:\($0)/hook" }
        try #require(origins.count == setting.origins)
        report("started setting=\(setting.rawValue) origins=\(origins.count) rounds=60 senders=10"
            + " timeout=1 TLS=\(directory != nil)")
        let counts = HTTPTransportBox(Counts())
        for round in 0..<60 {
            await withTaskGroup(of: Void.self) { group in
                for sender in 0..<10 {
                    group.addTask {
                        await send(sender: sender, round: round, origins: origins, counts: counts)
                    }
                }
            }
            let value = counts.value
            report("progress round=\(round) success=\(value.success) timeout=\(value.timeout) other=\(value.other)")
        }
        let value = counts.value
        report("BODY_RESULTS attempted=600 success=\(value.success) timeout=\(value.timeout) other=\(value.other)"
            + " receivers: \(receivers.ask("stats"))")
    }

    private func send(sender: Int, round: Int, origins: [String], counts: HTTPTransportBox<Counts>) async {
        let body = "\(sender)-\(round)"
        let transport = URLSessionWebhookTransport()
        do {
            let url = URL(string: origins[(sender + round * 3) % origins.count])!
            let response: MCPWebhookResponse
            var isExpected = true
            if setting.isHeadOnly(sender: sender) {
                response = try await transport.post(url: url, headers: [:], body: Data(body.utf8), timeout: 1)
            } else {
                response = try await transport.post(
                    url: url, headers: [:], body: Data(body.utf8), timeout: 1, maxResponseBytes: 4096)
                let answer = response.body.flatMap { String(bytes: $0, encoding: .utf8) }
                isExpected = answer?.hasSuffix(":\(body)") == true
            }
            if response.statusCode != 200 || !isExpected {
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

/// Runs docs/diagnostics/webhook-tls-receivers.py and talks to it line by line.
private final class MeasurementHelper {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private(set) var greeting = ""

    /// The ports in the greeting of a `receivers` helper.
    var ports: [Int] { greeting.split(separator: " ").dropFirst().compactMap { Int($0) } }

    init(python: String, arguments: [String]) throws {
        let script = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("docs/diagnostics/webhook-tls-receivers.py")
        process.executableURL = URL(fileURLWithPath: python)
        process.arguments = ["-I", script.nativePath] + arguments
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        greeting = readLine()
    }

    func ask(_ command: String) -> String {
        guard process.isRunning else { return "helper ended with \(process.terminationStatus)" }
        try? input.fileHandleForWriting.write(contentsOf: Data("\(command)\n".utf8))
        return readLine()
    }

    func stop() {
        guard process.isRunning else { return }
        try? input.fileHandleForWriting.write(contentsOf: Data("quit\n".utf8))
        process.waitUntilExit()
    }

    private func readLine() -> String {
        var line = Data()
        while let byte = try? output.fileHandleForReading.read(upToCount: 1), byte.first != 0x0A, !byte.isEmpty {
            line.append(byte)
        }
        return (String(data: line, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The first Python that can speak TLS. Windows puts a Store placeholder on the path.
    static func findPython(_ environment: [String: String]) -> String? {
        #if os(Windows)
        let path = environment.first { $0.key.uppercased() == "PATH" }?.value ?? ""
        let candidates = path.split(separator: ";").filter { !$0.contains("WindowsApps") }.map { "\($0)\\python.exe" }
        #else
        let candidates = ["/usr/bin/python3"]
        #endif
        return candidates.first { candidate in
            guard FileManager.default.fileExists(atPath: candidate) else { return false }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: candidate)
            process.arguments = ["-I", "-c", "import ssl, http.server"]
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return false }
            process.waitUntilExit()
            return process.terminationStatus == 0
        }
    }
}

extension URL {
    /// The path as another program expects it: `C:\\…` without a leading slash on Windows.
    fileprivate var nativePath: String {
        withUnsafeFileSystemRepresentation { $0.map { String(cString: $0) } } ?? path
    }
}

private func report(_ text: String) {
    FileHandle.standardOutput.write(Data("W465 \(text)\n".utf8))
}
#endif
