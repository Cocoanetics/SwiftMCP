#if Server
import Testing
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import HTTPTypes
@testable import SwiftMCP

@Suite("HTTP exchange observer", .timeLimit(.minutes(1)))
struct HTTPExchangeObserverTests {

    final class Observer: HTTPExchangeObserver {
        private let limitBox: HTTPTransportBox<Int?>
        private let seen = HTTPTransportBox<[HTTPExchange]>([])

        init(limit: Int?) { limitBox = HTTPTransportBox(limit) }

        var limit: Int? {
            get { limitBox.value }
            set { limitBox.value = newValue }
        }
        var exchanges: [HTTPExchange] { seen.value }

        func bodyCaptureLimit(for head: HTTPRequest) -> Int? { limitBox.value }
        func exchangeEnded(_ exchange: HTTPExchange) { seen.modify { $0.append(exchange) } }

        /// The first `count` exchanges, once they were reported.
        func wait(for count: Int) async throws -> [HTTPExchange] {
            while exchanges.count < count { try await Task.sleep(nanoseconds: 5_000_000) }
            return exchanges
        }
    }

    private let headers: HTTPFields = [
        .accept: "application/json, text/event-stream", .contentType: "application/json"
    ]

    private func makeAdapter(_ observer: Observer) -> (InMemoryHTTPServerAdapter, HTTPSSETransport) {
        let transport = HTTPSSETransport(server: Calculator())
        transport.exchangeObserver = observer
        return (InMemoryHTTPServerAdapter(engine: transport), transport)
    }

    private func initializeBody() throws -> Data {
        try HTTPTransportTestHelpers.encode(HTTPTransportTestHelpers.initializeRequest())
    }

    @Test("A streamed reply is reported once, with both bodies, and reaches the client unchanged")
    func streamedReply() async throws {
        let observer = Observer(limit: 1 << 20)
        let (adapter, _) = makeAdapter(observer)
        let body = try initializeBody()

        let reply = await adapter.send(method: .post, path: "/mcp", headerFields: headers, body: body)
        guard case .sse(let stream) = reply.body else {
            Issue.record("expected a stream")
            return
        }
        #expect(observer.exchanges.isEmpty)
        var received = Data()
        for await chunk in stream { received.append(chunk) }

        let exchange = try #require(observer.exchanges.first)
        #expect(observer.exchanges.count == 1)
        #expect(exchange.request.path == "/mcp")
        #expect(exchange.requestBody.prefix == body)
        #expect(exchange.status == .ok)
        #expect(exchange.isStreamed)
        #expect(exchange.outcome == .completed)
        #expect(!received.isEmpty)
        #expect(exchange.responseBody.prefix == received)
        #expect(!exchange.responseBody.isTruncated)
        #expect(exchange.responseHeaderFields[.mcpSessionID] != nil)
        #expect(exchange.responseHeaderFields == reply.headerFields)
    }

    @Test("A request rejected before authorization is reported with its status, reply and written fields")
    func rejectedRequest() async throws {
        let observer = Observer(limit: 1 << 20)
        let (adapter, _) = makeAdapter(observer)

        let reply = await adapter.send(method: .post, path: "/mcp", headerFields: headers)

        let exchange = try #require(observer.exchanges.first)
        #expect(exchange.status == .badRequest)
        #expect(!exchange.isStreamed)
        #expect(exchange.requestBody.byteCount == 0)
        #expect(String(bytes: exchange.responseBody.prefix, encoding: .utf8) == "Request body required.")
        #expect(exchange.responseHeaderFields == reply.headerFields)
        #expect(exchange.responseHeaderFields[.accessControlAllowOrigin] == "*")
    }

    @Test("The capture limit cuts what is kept, not what is counted")
    func captureLimit() async throws {
        let observer = Observer(limit: 10)
        let (adapter, _) = makeAdapter(observer)
        let body = try initializeBody()

        let reply = await adapter.send(method: .post, path: "/mcp", headerFields: headers, body: body)
        guard case .sse(let stream) = reply.body else {
            Issue.record("expected a stream")
            return
        }
        var received = 0
        for await chunk in stream { received += chunk.count }

        let exchange = try #require(observer.exchanges.first)
        #expect(exchange.requestBody.prefix == body.prefix(10))
        #expect(exchange.requestBody.byteCount == body.count)
        #expect(exchange.responseBody.prefix.count == 10)
        #expect(exchange.responseBody.byteCount == received)
        #expect(exchange.responseBody.isTruncated)
    }

    @Test("The observer can be switched on and off between requests")
    func switchedAtRuntime() async throws {
        let observer = Observer(limit: nil)
        let (adapter, _) = makeAdapter(observer)

        _ = await adapter.send(method: .get, path: "/nowhere")
        #expect(observer.exchanges.isEmpty)

        observer.limit = 0
        _ = await adapter.send(method: .get, path: "/nowhere")
        #expect(observer.exchanges.map(\.status) == [.notFound])

        observer.limit = nil
        _ = await adapter.send(method: .get, path: "/nowhere")
        #expect(observer.exchanges.count == 1)
    }

    @Test("A client that leaves mid-stream is reported as interrupted, and its stream still ends")
    func clientLeaves() async throws {
        let observer = Observer(limit: 0)
        let ended = HTTPTransportBox(false)
        let request = HTTPRequest(method: .get, scheme: "http", authority: "memory", path: "/mcp")
        let recorder = try #require(HTTPExchangeRecorder(observer: observer, request: request))
        let (source, continuation) = AsyncStream<Data>.makeStream()
        continuation.onTermination = { _ in ended.value = true }
        continuation.yield(Data("data: 1\n\n".utf8))

        let consumer = Task {
            let response = recorder.recordingResponse(
                EngineResponse(status: .ok, headerFields: [:], body: .sse(stream: source, registration: nil)))
            guard case .sse(let stream, _) = response.body else { return }
            for await _ in stream {}
        }
        while recorder.responseByteCount == 0 { try await Task.sleep(nanoseconds: 5_000_000) }
        consumer.cancel()

        let exchange = try #require(try await observer.wait(for: 1).first)
        #expect(exchange.outcome == .interrupted)
        #expect(exchange.responseBody.byteCount == 9)
        while !ended.value { try await Task.sleep(nanoseconds: 5_000_000) }
    }

    @Test("A response stream nobody reads is reported when it is dropped")
    func droppedStream() async throws {
        let observer = Observer(limit: 0)
        let request = HTTPRequest(method: .get, scheme: "http", authority: "memory", path: "/mcp")
        do {
            let recorder = try #require(HTTPExchangeRecorder(observer: observer, request: request))
            let (source, _) = AsyncStream<Data>.makeStream()
            _ = recorder.recordingResponse(
                EngineResponse(status: .ok, headerFields: [:], body: .sse(stream: source, registration: nil)))
        }
        #expect(try await observer.wait(for: 1).map(\.outcome) == [.interrupted])
    }

    @Test("A buffered reply is reported once the adapter says whether it wrote it")
    func bufferedReplyAwaitsAdapter() throws {
        let observer = Observer(limit: 0)
        let request = HTTPRequest(method: .get, scheme: "http", authority: "memory", path: "/mcp")
        let recorder = try #require(HTTPExchangeRecorder(observer: observer, request: request))
        let response = recorder.recordingResponse(
            EngineResponse(status: .ok, headerFields: [:], body: .buffered(Data("late".utf8))))
        #expect(observer.exchanges.isEmpty)

        response.ended(written: false)
        response.ended(written: true)
        let exchange = try #require(observer.exchanges.first)
        #expect(observer.exchanges.count == 1)
        #expect(exchange.outcome == .interrupted)
        #expect(exchange.responseHeaderFields == HTTPResponseDefaults.buffered([:], bodyLength: 4))
    }

    @Test("A buffered reply its adapter never reports on counts as written once released")
    func bufferedReplyReleased() async throws {
        let observer = Observer(limit: 0)
        let request = HTTPRequest(method: .get, scheme: "http", authority: "memory", path: "/mcp")
        do {
            let recorder = try #require(HTTPExchangeRecorder(observer: observer, request: request))
            _ = recorder.recordingResponse(EngineResponse(status: .ok, headerFields: [:], body: .buffered(nil)))
        }
        #expect(try await observer.wait(for: 1).map(\.outcome) == [.completed])
    }

    @Test("Over a socket, replies arrive intact with an observer installed")
    func overSocket() async throws {
        let observer = Observer(limit: 1 << 20)
        let transport = HTTPSSETransport(server: Calculator(), host: "127.0.0.1", port: 0)
        transport.exchangeObserver = observer
        try await transport.start()
        do {
            var request = URLRequest(url: try #require(URL(string: "http://127.0.0.1:\(transport.port)/mcp")))
            request.httpMethod = "POST"
            request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try initializeBody()
            let (data, _) = try await URLSession.shared.data(for: request)
            let exchange = try #require(try await observer.wait(for: 1).first)
            #expect(exchange.requestBody.prefix == request.httpBody)
            #expect(exchange.responseBody.prefix == data)
        } catch {
            try? await transport.stop()
            throw error
        }
        try await transport.stop()
    }
}
#endif
