#if Server && os(Windows) && compiler(>=6.4) && compiler(<6.5)
import Foundation
import SwiftCross
import Testing
@testable import SwiftMCP

@Suite("Windows webhook HTTPS retirement", .tags(.unit), .loopbackExclusive, .timeLimit(.minutes(3)))
struct WebhookHTTPSRetirementTests {
    private final class Fixture {
        let process = Process()
        let ready = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var events: URL { ready.appendingPathExtension("events") }
        var stopSignal: URL { ready.appendingPathExtension("stop") }

        init() throws {
            let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Fixtures/WebhookHTTPS")
            let trust = try #require(ProcessInfo.processInfo.environment["SWIFTMCP_WEBHOOK_TLS"])
            let python = try #require(ProcessInfo.processInfo.environment["SWIFTMCP_WEBHOOK_PYTHON"])
            try #require(!python.isEmpty && FileManager.default.fileExists(atPath: python))
            process.executableURL = URL(fileURLWithPath: python)
            process.arguments = [root.appendingPathComponent("receiver.py").path, ready.path, trust]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            try process.run()
        }

        func stop() throws {
            if process.isRunning {
                try Data().write(to: stopSignal)
                process.waitUntilExit() // Python's independent watchdog bounds this wait.
            }
            try #require(process.terminationStatus == 0)
        }

        deinit {
            if process.isRunning {
                try? Data().write(to: stopSignal)
                process.waitUntilExit()
            }
            for path in [ready, events, stopSignal] { try? FileManager.default.removeItem(at: path) }
        }
    }

    /// Ignore only an unfinished final JSONL record while the fixture is writing.
    private static func events(at url: URL) -> [WebhookFixtureEvent] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return WebhookFixtureEvents.decode(data)
    }

    @Test("Retire retained TLS connections before testing head/body cancellation separately")
    func repeatedHTTPSRetirement() async throws {
        let fixture = try Fixture()
        defer { withExtendedLifetime(fixture) {} }
        let ready = fixture.ready
        try #require(await HTTPTransportTestHelpers.waitForCondition {
            FileManager.default.fileExists(atPath: ready.path)
        })
        let ports = try JSONDecoder().decode([Int].self, from: Data(contentsOf: ready))
        try #require(ports.count == 72)
        let initialRetirements = WebhookFoundationSession.originPool.retirementCount
        var connections: [String] = []
        // Only fully consumed keep-alive responses in this phase. No head-only,
        // bounded-read cancellation, deadlines or server closes can empty them.
        for round in 0..<3 {
            for port in ports {
                let connection = try await retainedEcho(port: port, token: "\(round)-\(port)", events: fixture.events)
                connections.append(connection)
                #expect(WebhookFoundationSession.originPool.liveCount <= 64)
            }
        }
        let expectedClosed = Set(connections.dropLast(16))
        let eventFile = fixture.events
        #expect(await HTTPTransportTestHelpers.waitForCondition {
            let closed = Set(Self.events(at: eventFile).filter { $0.event == "closed" }.map(\.connection))
            return closed.isSuperset(of: expectedClosed)
        })
        #expect(expectedClosed.count >= 100)
        #expect(WebhookFoundationSession.originPool.retirementCount - initialRetirements >= expectedClosed.count)
        let closed = Set(Self.events(at: eventFile).filter { $0.event == "closed" }.map(\.connection))
        #expect(closed.isDisjoint(with: connections.suffix(16)))
        try await checkCancellationAndDeadline(port: ports[0])
        try fixture.stop()
        let folder = try #require(ProcessInfo.processInfo.environment["SWIFTMCP_WEBHOOK_TLS"])
        let proof = "connections=\(connections.count), evicted=\(expectedClosed.count), retained=16"
        try Data(proof.utf8).write(to: URL(fileURLWithPath: folder).appendingPathComponent("completed.txt"))
    }

    private func retainedEcho(port: Int, token: String, events: URL) async throws -> String {
        let body = Data(token.utf8)
        for _ in 0..<2 {
            let echo = try await URLSessionWebhookTransport().post(
                url: URL(string: "https://127.0.0.1:\(port)/echo")!, headers: [:], body: body,
                timeout: 10, maxResponseBytes: 4096
            )
            #expect(echo.body == body)
            try #require(await HTTPTransportTestHelpers.waitForCondition {
                WebhookFoundationSession.inFlightCount == 0
            })
        }
        let recorded = await HTTPTransportTestHelpers.waitForCondition {
            Self.events(at: events).filter { $0.event == "response" && $0.token == token }.count == 2
        }
        let eventData = (try? Data(contentsOf: events)) ?? Data()
        let decoded = Self.events(at: events)
        try #require(recorded, "Fixture events: bytes=\(eventData.count), decoded=\(decoded.count), " +
                     "LF=\(eventData.filter { $0 == 10 }.count), CR=\(eventData.filter { $0 == 13 }.count)")
        let responses = Self.events(at: events).filter { $0.event == "response" && $0.token == token }
        try #require(responses.count == 2)
        let connection = try #require(responses.first?.connection)
        #expect(responses.allSatisfy { $0.connection == connection })
        #expect(!Self.events(at: events).contains { $0.event == "closed" && $0.connection == connection })
        return connection
    }

    private func checkCancellationAndDeadline(port: Int) async throws {
        let pool = WebhookFoundationSession.originPool
        let transport = URLSessionWebhookTransport()
        let base = "https://127.0.0.1:\(port)"
        let body = Data("bounded-response".utf8)
        let bounded = try await transport.post(
            url: URL(string: "\(base)/echo")!, headers: [:], body: body, timeout: 10, maxResponseBytes: 4
        )
        #expect(bounded.body == body.prefix(4))
        let head = try await transport.post(
            url: URL(string: "\(base)/redirect")!, headers: [:], body: body, timeout: 10
        )
        #expect(head.statusCode == 302)
        #expect(head.body == nil)
        let silent = URL(string: "\(base)/silent")!
        let operation = Task { try await transport.post(url: silent, headers: [:], body: Data(), timeout: 10) }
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
