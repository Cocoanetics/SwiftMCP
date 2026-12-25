#if Server
import Foundation
import Testing
@testable import SwiftMCP

@Suite("Local webhook receiver", .loopbackShared, .timeLimit(.minutes(1)))
struct LocalWebhookReceiverTests {
    private func status(of receiver: LocalWebhookReceiver) async throws -> Int {
        let url = URL(string: "http://127.0.0.1:\(receiver.port)\(receiver.path)")!
        return try await URLSessionWebhookTransport().post(url: url, headers: [:], body: Data(), timeout: 20).statusCode
    }

    @Test("A stopped receiver does not take the clients of the next ones")
    func stoppedReceiverLeavesOthersAlone() async throws {
        let answer = DispatchSemaphore(value: 0)
        let stopped = try LocalWebhookReceiver { _, _ in answer.wait(); return (200, [:]) }
        async let last = status(of: stopped)
        #expect(await HTTPTransportTestHelpers.waitForCondition { !stopped.requests.isEmpty })

        // Its thread is busy with a request. When it gets back to accepting, others are listening.
        stopped.stop()
        let others = try (0..<8).map { _ in try LocalWebhookReceiver { _, _ in (200, [:]) } }
        defer { others.forEach { $0.stop() } }
        answer.signal()
        #expect(try await last == 200)

        for _ in 0..<3 {
            for receiver in others {
                #expect(try await status(of: receiver) == 200)
            }
        }
    }
}
#endif
