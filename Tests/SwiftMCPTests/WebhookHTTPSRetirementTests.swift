#if Server && os(Windows) && compiler(>=6.4) && compiler(<6.5)
import Foundation
import SwiftCross
import Testing
@testable import SwiftMCP

/// The Windows test launcher installs only the fixture certificate and supplies
/// SSL_CERT_FILE before Foundation initializes curl. No trust bypass in production.
@Suite("Windows webhook HTTPS retirement", .tags(.unit), .loopbackShared, .timeLimit(.minutes(3)))
struct WebhookHTTPSRetirementTests {
    @Test("Repeated pooled TLS eviction, cancellation, redirects and bounded bodies")
    func repeatedHTTPSRetirement() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/WebhookHTTPS")
        let ready = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: ready) }
        let python = try #require(ProcessInfo.processInfo.environment["PATH"]?.components(separatedBy: ";")
            .map { URL(fileURLWithPath: $0).appendingPathComponent("python.exe") }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) })
        let process = Process()
        let input = Pipe()
        process.executableURL = python
        process.arguments = [root.appendingPathComponent("receiver.py").path, ready.path]
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        defer {
            try? input.fileHandleForWriting.close()
            process.waitUntilExit()
        }
        let started = await HTTPTransportTestHelpers.waitForCondition {
            FileManager.default.fileExists(atPath: ready.path)
        }
        try #require(started)
        let ports = try JSONDecoder().decode([Int].self, from: Data(contentsOf: ready))
        let transport = URLSessionWebhookTransport()
        let initialRetirements = WebhookFoundationSession.originPool.retirementCount
        for round in 0..<3 {
            for port in ports {
                let base = "https://127.0.0.1:\(port)"
                let body = Data("round-\(round)-port-\(port)".utf8)
                let echo = try await transport.post(
                    url: URL(string: "\(base)/echo")!, headers: [:], body: body,
                    timeout: 10, maxResponseBytes: 4096
                )
                #expect(echo.body == body)
                let bounded = try await transport.post(
                    url: URL(string: "\(base)/echo")!, headers: [:], body: body,
                    timeout: 10, maxResponseBytes: 4
                )
                #expect(bounded.body == body.prefix(4))
                let head = try await transport.post(
                    url: URL(string: "\(base)/redirect")!, headers: [:], body: body, timeout: 10
                )
                #expect(head.statusCode == 302)
                #expect(head.body == nil)
                #expect(await HTTPTransportTestHelpers.waitForCondition { WebhookFoundationSession.inFlightCount == 0 })
                #expect(WebhookFoundationSession.originPool.liveCount <= 64)
            }
        }
        #expect(WebhookFoundationSession.originPool.retirementCount - initialRetirements >= 100)
        try await checkCancellationAndDeadline(port: ports[0])
    }

    private func checkCancellationAndDeadline(port: Int) async throws {
        let pool = WebhookFoundationSession.originPool
        let transport = URLSessionWebhookTransport()
        let silent = URL(string: "https://127.0.0.1:\(port)/silent")!
        let operation = Task {
            try await transport.post(url: silent, headers: [:], body: Data(), timeout: 10)
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        operation.cancel()
        await #expect(throws: CancellationError.self) { try await operation.value }
        let error = await #expect(throws: URLError.self) {
            try await transport.post(url: silent, headers: [:], body: Data(), timeout: 0.1)
        }
        #expect(error?.code == .timedOut)
        #expect(await HTTPTransportTestHelpers.waitForCondition { pool.inFlightCount == 0 })
    }
}
#endif
