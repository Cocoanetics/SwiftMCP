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

@Suite("Webhook transport lifecycle", .tags(.unit), .loopbackExclusive, .timeLimit(.minutes(1)))
struct WebhookTransportLifecycleTests {
    @Test("Webhook delivery and verification enforce the whole-request timeout")
    func webhookWholeRequestTimeout() async throws {
        let silence = AsyncStream<Never>.makeStream()
        let server = HTTPSSETransport(host: "127.0.0.1", port: 0)
        server.addRoute(.post, "/silent", handler: { _ in
            for await _ in silence.stream {}
            return HTTPRouteResponse<Data?>(status: .ok, body: nil)
        })
        server.addRoute(.post, "/trickle", handler: { _ in
            let deadline = ProcessInfo.processInfo.systemUptime + 3
            let blanks = AsyncStream<Data>(unfolding: {
                guard ProcessInfo.processInfo.systemUptime < deadline else { return nil }
                try? await Task.sleep(nanoseconds: 20_000_000)
                return Data(" ".utf8)
            })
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

            // On the Mac the server notices that a client has left only once the route has answered.
            silence.continuation.finish()
            #expect(await HTTPTransportTestHelpers.waitForCondition { server.adapterConnectionCount == 0 })
            try await server.stop()
        } catch {
            silence.continuation.finish()
            try? await server.stop()
            throw error
        }
    }

    @Test("Head-only deliveries time out while complete header lines keep arriving")
    func webhookHeaderTrickleTimesOut() async throws {
        let server = try KeepAliveTestServer(trickleHeaders: true)
        defer { server.stop() }
        let error = await #expect(throws: URLError.self) {
            _ = try await URLSessionWebhookTransport().post(
                url: URL(string: "http://127.0.0.1:\(server.port)/hook")!,
                headers: [:], body: Data("{}".utf8), timeout: 0.5
            )
        }
        #expect(error?.code == .timedOut)
        #expect(await HTTPTransportTestHelpers.waitForCondition { server.activeConnections == 0 })
    }

    @Test("Already cancelled webhook requests leave no task or router entry")
    func webhookCancelledBeforeStarting() async throws {
        let receiver = try LocalWebhookReceiver { _, _ in (200, [:]) }
        defer { receiver.stop() }
        let url = URL(string: "http://127.0.0.1:\(receiver.port)\(receiver.path)")!
        let operation = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            _ = try await URLSessionWebhookTransport().post(url: url, headers: [:], body: Data(), timeout: 5)
        }
        await #expect(throws: CancellationError.self) { try await operation.value }
        #expect(receiver.requests.isEmpty)
        #if canImport(FoundationNetworking)
        #expect(await HTTPTransportTestHelpers.waitForCondition { WebhookFoundationSession.inFlightCount == 0 })
        #endif
    }

    @Test("Cancelling a connection attempt does not hold up a delivery to another host")
    func webhookCancelledConnectionDoesNotBlockOthers() async throws {
        let silent = try SilentEndpoint()
        defer { silent.stop() }
        let receiver = try LocalWebhookReceiver { _, _ in (200, [:]) }
        defer { receiver.stop() }
        let attempt = Task {
            try await URLSessionWebhookTransport().post(url: silent.url, headers: [:], body: Data(), timeout: 50)
        }
        // Time for the attempt to begin, which cannot be seen from outside.
        try await Task.sleep(nanoseconds: 100_000_000)
        attempt.cancel()
        let response = try await URLSessionWebhookTransport().post(
            url: URL(string: "http://localhost:\(receiver.port)\(receiver.path)")!,
            headers: [:], body: Data(), timeout: 20
        )
        #expect(response.statusCode == 200)
        _ = await attempt.result
    }

    @Test("Webhook transport does not trap on unusual timeouts",
          arguments: [TimeInterval.infinity, .nan, -1, 0, -.infinity])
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
            #expect(receiver.requests.isEmpty)
        }
    }

    @Test("Webhook delivery and verification cancel endless responses and close their connections")
    func webhookCancelsEndlessResponse() async throws {
        let server = HTTPSSETransport(host: "127.0.0.1", port: 0)
        server.addRoute(.post, "/endless", handler: { _ in
            let body = AsyncStream<Data>(unfolding: {
                try? await Task.sleep(nanoseconds: 10_000_000)
                return Data(repeating: 0x61, count: 1024)
            })
            return HTTPRouteResponse(status: .ok, headerFields: [.contentType: "text/plain"], body: body)
        })
        try await server.start()
        let url = URL(string: "http://127.0.0.1:\(server.port)/endless")!
        let transport = URLSessionWebhookTransport()

        do {
            // Longer than the conditions wait, so that it cannot be the timeout that ends the response.
            let delivery = try await transport.post(url: url, headers: [:], body: Data("{}".utf8), timeout: 50)
            #expect(delivery.statusCode == 200)
            #expect(delivery.body == nil)
            #expect(await HTTPTransportTestHelpers.waitForCondition { server.adapterConnectionCount == 0 })

            let verification = try await transport.post(
                url: url, headers: [:], body: Data("{}".utf8), timeout: 50, maxResponseBytes: 64
            )
            #expect(verification.statusCode == 200)
            #expect(verification.body == Data(repeating: 0x61, count: 64))
            #expect(await HTTPTransportTestHelpers.waitForCondition { server.adapterConnectionCount == 0 })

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
                url: URL(string: "\(base)/fast")!, headers: [:], body: Data("{}".utf8), timeout: 20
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
        let server = try KeepAliveTestServer()
        defer { server.stop() }

        let url = URL(string: "http://127.0.0.1:\(server.port)/hook")!
        let transport = URLSessionWebhookTransport()

        for index in 0..<5 {
            let delivery = try await transport.post(
                url: url, headers: ["Content-Type": "application/json"],
                body: Data("{\"i\":\(index)}".utf8), timeout: 20
            )
            #expect(delivery.statusCode == 200)
            #expect(delivery.body == nil)

            let verify = try await transport.post(
                url: url, headers: ["Content-Type": "application/json"],
                body: Data("{\"v\":\(index)}".utf8), timeout: 20, maxResponseBytes: 4096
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

    @Test("Requests one after another all get through to a SwiftMCP server")
    func webhookSequentialRequestsToSwiftMCP() async throws {
        let server = HTTPSSETransport(host: "127.0.0.1", port: 0)
        server.addRoute(.post, "/hook", handler: { HTTPRouteResponse<Data?>(status: .ok, body: $0.body ?? nil) })
        try await server.start()
        let url = URL(string: "http://127.0.0.1:\(server.port)/hook")!
        let transport = URLSessionWebhookTransport()

        do {
            for number in 0..<4 {
                let body = Data("\(number)".utf8)
                let delivery = try await transport.post(url: url, headers: [:], body: body, timeout: 20)
                #expect(delivery.statusCode == 200)
                let verification = try await transport.post(
                    url: url, headers: [:], body: body, timeout: 20, maxResponseBytes: 100
                )
                #expect(verification.body == body)
            }
            try await server.stop()
        } catch {
            try? await server.stop()
            throw error
        }
    }
}

// MARK: - Receivers that keep their connections

extension WebhookTransportLifecycleTests {
    /// Exercises serial sessions across several receivers, including connection
    /// reuse when the receiver ignores our close header. A passing run does not
    /// establish that the intermittent Windows socket-close fault is fixed (#465).
    @Test("Deliveries to more receivers than a session keeps connections for all get their own answer")
    func webhookManyReceiversKeepingConnections() async throws {
        let servers = try (0..<7).map { _ in try KeepAliveTestServer(ignoresClose: true) }
        defer { servers.forEach { $0.stop() } }
        let transport = URLSessionWebhookTransport()
        let lostReplies = HTTPTransportBox(0)
        #if os(Windows)
        // Each lost reply costs the whole limit.
        let timeout: TimeInterval = 5
        #else
        // Longer than a CI machine may stand still, since any timeout fails the test here.
        let timeout: TimeInterval = 30
        #endif

        try await withThrowingTaskGroup(of: Void.self) { group in
            for sender in 0..<10 {
                group.addTask {
                    for round in 0..<40 {
                        let port = servers[(sender + round * 3) % servers.count].port
                        let body = "\(sender)-\(round)"
                        do {
                            let response = try await transport.post(
                                url: URL(string: "http://127.0.0.1:\(port)/hook")!, headers: [:],
                                body: Data(body.utf8), timeout: timeout, maxResponseBytes: 4096
                            )
                            #expect(response.statusCode == 200)
                            let answer = response.body.flatMap { String(bytes: $0, encoding: .utf8) }
                            #expect(answer?.hasSuffix(":\(body)") == true)
                        } catch let error as URLError where error.code == .timedOut {
                            lostReplies.modify { $0 += 1 }
                        }
                    }
                }
            }
            try await group.waitForAll()
        }

        #if os(Windows)
        // Windows loses a few replies in a thousand, which is a fault of its own (#471).
        #expect(lostReplies.value <= 20)
        #else
        #expect(lostReplies.value == 0)
        #endif
        #if canImport(FoundationNetworking)
        // Otherwise curl had no connection to close and this test shows nothing.
        #expect(servers.contains { $0.activeConnections > 0 })
        #expect(await HTTPTransportTestHelpers.waitForCondition { WebhookFoundationSession.inFlightCount == 0 })
        #endif
    }
}

// MARK: - Receivers that never answer

extension WebhookTransportLifecycleTests {
    @Test("Many deliveries to a receiver that never answers all end at their time limit")
    func webhookConcurrentSilentDeliveriesTimeOut() async throws {
        let server = try KeepAliveTestServer(neverAnswers: true)
        defer { server.stop() }
        let url = URL(string: "http://127.0.0.1:\(server.port)/hook")!
        let transport = URLSessionWebhookTransport()
        let count = 48

        // At 1 second, the shortest limit of a request itself, both limits used to run out together.
        await withTaskGroup(of: Void.self) { group in
            for number in 0..<count {
                group.addTask {
                    let start = ProcessInfo.processInfo.systemUptime
                    let error = await #expect(throws: URLError.self) {
                        if number.isMultiple(of: 2) {
                            _ = try await transport.post(url: url, headers: [:], body: Data("{}".utf8), timeout: 1)
                        } else {
                            _ = try await transport.post(
                                url: url, headers: [:], body: Data("{}".utf8), timeout: 1, maxResponseBytes: 4096
                            )
                        }
                    }
                    #expect(error?.code == .timedOut)
                    let elapsed = ProcessInfo.processInfo.systemUptime - start
                    #expect(elapsed > 0.9 && elapsed < 15)
                }
            }
        }

        #expect(server.acceptedConnections == count)
        #expect(await HTTPTransportTestHelpers.waitForCondition { server.activeConnections == 0 })
        #if canImport(FoundationNetworking)
        #expect(await HTTPTransportTestHelpers.waitForCondition { WebhookFoundationSession.inFlightCount == 0 })
        #endif
    }

    @Test("Only Apple platforms give the request the same time limit as the delivery",
          arguments: [(0.5, 1), (1, 1), (10, 10), (1e12, 31_536_000), (.infinity, 31_536_000)])
    func webhookRequestTimeout(timeout: TimeInterval, limit: TimeInterval) {
        let request = URLSessionWebhookTransport.makeRequest(
            url: URL(string: "http://127.0.0.1/hook")!, headers: [:], body: Data(), timeout: timeout
        )
        #if canImport(FoundationNetworking)
        #expect(request.timeoutInterval >= limit + 30)
        // Foundation converts it to whole milliseconds.
        #expect(request.timeoutInterval < 40_000_000)
        #else
        #expect(request.timeoutInterval == limit)
        #endif
    }
}
#endif
