//
//  WebhookTransportLifecycleTests.swift
//  SwiftMCP
//
//  Webhook transport lifecycle tests: whole-request timeouts (including
//  trickling receivers on Linux), endless-response cancellation, unblocked
//  per-host concurrency, and clean connection/router teardown.
//

#if Server
import Foundation
import HTTPTypes
import SwiftCross
import Testing
@testable import SwiftMCP

@Suite("Webhook transport lifecycle", .tags(.unit), .loopbackShared, .timeLimit(.minutes(1)))
struct WebhookTransportLifecycleTests {
    @Test("Webhook delivery and verification enforce the whole-request timeout")
    func webhookWholeRequestTimeout() async throws {
        let silence = AsyncStream<Never>.makeStream()
        let dropped = AsyncStream<Void>.makeStream()
        let server = HTTPSSETransport(host: "127.0.0.1", port: 0)
        server.addRoute(.post, "/silent", handler: { _ in
            for await _ in silence.stream {}
            return HTTPRouteResponse<Data?>(status: .ok, body: nil)
        })
        server.addRoute(.post, "/trickle", handler: { _ in
            let blanks = AsyncStream<Data>(unfolding: {
                try? await Task.sleep(nanoseconds: 20_000_000)
                return Data(" ".utf8)
            }, onCancel: { dropped.continuation.finish() })
            return HTTPRouteResponse(status: .ok, headerFields: [.contentType: "text/plain"], body: blanks)
        })
        try await server.start()
        let base = "http://127.0.0.1:\(server.port)"
        let transport = URLSessionWebhookTransport()

        do {
            // Silent receiver: head-only delivery times out at the limit.
            let silentStart = ProcessInfo.processInfo.systemUptime
            let silentError = await #expect(throws: URLError.self) {
                _ = try await transport.post(
                    url: URL(string: "\(base)/silent")!, headers: [:], body: Data("{}".utf8), timeout: 0.5
                )
            }
            #expect(silentError?.code == .timedOut)
            let silentElapsed = ProcessInfo.processInfo.systemUptime - silentStart
            #expect(silentElapsed > 0.4 && silentElapsed < 15)

            // Trickling receiver: callback verification (reading up to 4096 bytes)
            // times out at the whole-request limit instead of resetting per byte.
            let trickleStart = ProcessInfo.processInfo.systemUptime
            let trickleError = await #expect(throws: URLError.self) {
                _ = try await transport.post(
                    url: URL(string: "\(base)/trickle")!, headers: [:],
                    body: Data("{}".utf8), timeout: 0.5, maxResponseBytes: 4096
                )
            }
            #expect(trickleError?.code == .timedOut)
            let trickleElapsed = ProcessInfo.processInfo.systemUptime - trickleStart
            #expect(trickleElapsed > 0.4 && trickleElapsed < 15)

            for await _ in dropped.stream {}
            silence.continuation.finish()
            try await server.stop()
        } catch {
            silence.continuation.finish()
            try? await server.stop()
            throw error
        }
    }

    @Test("Webhook transport does not trap on unusual timeouts", arguments: [TimeInterval.infinity, .nan, -1])
    func webhookUnusualTimeoutsDoNotTrap(timeout: TimeInterval) async throws {
        let receiver = try LocalWebhookReceiver { _, _ in (200, [:]) }
        defer { receiver.stop() }
        let url = URL(string: "http://127.0.0.1:\(receiver.port)\(receiver.path)")!
        let transport = URLSessionWebhookTransport()

        if timeout == .infinity {
            let response = try await transport.post(url: url, headers: [:], body: Data("{}".utf8), timeout: timeout)
            #expect(response.statusCode == 200)
        } else {
            let error = await #expect(throws: URLError.self) {
                _ = try await transport.post(url: url, headers: [:], body: Data("{}".utf8), timeout: timeout)
            }
            #expect(error?.code == .timedOut)
        }
    }

    @Test("Webhook delivery and verification cancel endless responses and close their connections")
    func webhookCancelsEndlessResponse() async throws {
        let droppedDelivery = AsyncStream<Void>.makeStream()
        let droppedVerify = AsyncStream<Void>.makeStream()
        let server = HTTPSSETransport(host: "127.0.0.1", port: 0)
        server.addRoute(.post, "/endless-delivery", handler: { _ in
            let stream = AsyncStream<Data>(unfolding: {
                try? await Task.sleep(nanoseconds: 10_000_000)
                return Data(repeating: 0x61, count: 1024)
            }, onCancel: { droppedDelivery.continuation.finish() })
            return HTTPRouteResponse(status: .ok, headerFields: [.contentType: "text/plain"], body: stream)
        })
        server.addRoute(.post, "/endless-verify", handler: { _ in
            let stream = AsyncStream<Data>(unfolding: {
                try? await Task.sleep(nanoseconds: 10_000_000)
                return Data(repeating: 0x62, count: 1024)
            }, onCancel: { droppedVerify.continuation.finish() })
            return HTTPRouteResponse(status: .ok, headerFields: [.contentType: "text/plain"], body: stream)
        })
        try await server.start()
        let base = "http://127.0.0.1:\(server.port)"
        let transport = URLSessionWebhookTransport()

        do {
            let delivery = try await transport.post(
                url: URL(string: "\(base)/endless-delivery")!, headers: [:], body: Data("{}".utf8), timeout: 10
            )
            #expect(delivery.statusCode == 200)
            #expect(delivery.body == nil)
            for await _ in droppedDelivery.stream {}

            let verification = try await transport.post(
                url: URL(string: "\(base)/endless-verify")!, headers: [:],
                body: Data("{}".utf8), timeout: 10, maxResponseBytes: 64
            )
            #expect(verification.statusCode == 200)
            #expect(verification.body == Data(repeating: 0x62, count: 64))
            for await _ in droppedVerify.stream {}

            try await server.stop()
        } catch {
            try? await server.stop()
            throw error
        }
    }

    @Test("Stalled webhook deliveries do not block other deliveries to the same host")
    func webhookSlowHostDoesNotBlockConcurrentDeliveries() async throws {
        let arrived = HTTPTransportBox(0)
        let release = AsyncStream<Void>.makeStream()
        let server = HTTPSSETransport(host: "127.0.0.1", port: 0)
        server.addRoute(.post, "/slow", handler: { _ in
            arrived.modify { $0 += 1 }
            for await _ in release.stream {}
            return HTTPRouteResponse<Data?>(status: .ok, body: nil)
        })
        server.addRoute(.post, "/fast", handler: { _ in
            HTTPRouteResponse<Data?>(status: .ok, body: Data("ok".utf8))
        })
        try await server.start()
        let base = "http://127.0.0.1:\(server.port)"
        let transport = URLSessionWebhookTransport()

        do {
            let slowTasks = (0..<8).map { _ in
                Task {
                    try await transport.post(
                        url: URL(string: "\(base)/slow")!, headers: [:], body: Data("{}".utf8), timeout: 30
                    )
                }
            }
            // Wait until more than Foundation's default 6-connection host cap are in flight.
            #expect(await HTTPTransportTestHelpers.waitForCondition { arrived.value == 8 })

            // A 9th request to the same host must complete while all 8 are still held.
            let fast = try await transport.post(
                url: URL(string: "\(base)/fast")!, headers: [:], body: Data("{}".utf8), timeout: 5
            )
            #expect(fast.statusCode == 200)

            release.continuation.finish()
            for task in slowTasks {
                let response = try await task.value
                #expect(response.statusCode == 200)
            }
            try await server.stop()
        } catch {
            release.continuation.finish()
            try? await server.stop()
            throw error
        }
    }

    @Test("Sequential webhook requests leave no idle connections and no lingering router state")
    func webhookSequentialRequestsLeaveNoIdleConnections() async throws {
        let server = try KeepAliveTestServer(closeIdleAfterFirst: false)
        defer { server.stop() }

        let url = URL(string: "http://127.0.0.1:\(server.port)/hook")!
        let transport = URLSessionWebhookTransport()

        for index in 0..<5 {
            let delivery = try await transport.post(
                url: url, headers: ["Content-Type": "application/json"], body: Data("{\"i\":\(index)}".utf8), timeout: 5
            )
            #expect(delivery.statusCode == 200)
            #expect(delivery.body == nil)

            let verify = try await transport.post(
                url: url, headers: ["Content-Type": "application/json"],
                body: Data("{\"v\":\(index)}".utf8), timeout: 5, maxResponseBytes: 4096
            )
            #expect(verify.statusCode == 200)
            #expect(verify.body != nil)
        }

        #expect(await HTTPTransportTestHelpers.waitForCondition { server.activeConnections == 0 })
        #expect(server.acceptedConnections == 10)
        #if canImport(FoundationNetworking)
        #expect(await HTTPTransportTestHelpers.waitForCondition { WebhookFoundationSession.inFlightCount == 0 })
        #endif
    }
}
#endif
