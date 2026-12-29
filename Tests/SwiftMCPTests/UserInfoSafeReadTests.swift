#if Server
import SwiftCross
import Testing
@testable import SwiftMCP

@Suite("Isolated userinfo read deadlines")
struct UserInfoSafeReadTests {
    private final class State: @unchecked Sendable {
        let lock = NSLock()
        private var time: TimeInterval = 100
        private var calls = 0
        func now() -> TimeInterval { lock.withLock { time } }
        func advance(_ seconds: TimeInterval) { lock.withLock { time += seconds } }
        func call() -> Int { lock.withLock { calls += 1; return calls } }
        var count: Int { lock.withLock { calls } }
    }

    private static func response() -> (Data, URLResponse) {
        (Data("ok".utf8), URLResponse(url: URL(string: "https://example.com/userinfo")!,
                                  mimeType: "application/json", expectedContentLength: 2, textEncodingName: nil))
    }

    @Test("A response arriving past the former half-budget threshold still succeeds")
    func slowSuccess() async throws {
        let state = State()
        let (body, _) = try await UserInfoSafeRead.run(timeLimit: 10, now: { state.now() }, attempt: { deadline in
            _ = state.call()
            #expect(deadline == 110)
            state.advance(7)
            return Self.response()
        })
        #expect(body == Data("ok".utf8))
        #expect(state.count == 1)
    }

    @Test("HTTP responses never replay", arguments: [200, 302, 307, 401, 429, 503])
    func httpResponse(status: Int) async throws {
        let state = State()
        _ = try await UserInfoSafeRead.run(timeLimit: 10) { _ in
            _ = state.call()
            return (Data(), HTTPURLResponse(url: URL(string: "https://example.com/userinfo")!,
                                           statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
        #expect(state.count == 1)
    }

    @Test("Transport failures never replay", arguments: [10.0, .infinity])
    func transportFailure(limit: TimeInterval) async {
        let state = State()
        let error = await #expect(throws: URLError.self) {
            _ = try await UserInfoSafeRead.run(timeLimit: limit) { _ in
                _ = state.call()
                throw URLError(.timedOut)
            }
        }
        #expect(error?.code == .timedOut)
        #expect(state.count == 1)
    }

    @Test("Late success is rejected against the original deadline")
    func deadline() async {
        let state = State()
        let error = await #expect(throws: URLError.self) {
            _ = try await UserInfoSafeRead.run(timeLimit: 10, now: { state.now() }, attempt: { _ in
                _ = state.call()
                state.advance(10)
                return Self.response()
            })
        }
        #expect(error?.code == .timedOut)
        #expect(state.count == 1)
    }

    @Test("Invalid budgets never start a request", arguments: [0.0, -1, -.infinity, .nan])
    func noBudget(limit: TimeInterval) async {
        let state = State()
        await #expect(throws: URLError.self) {
            _ = try await UserInfoSafeRead.run(timeLimit: limit) { _ in
                _ = state.call()
                return Self.response()
            }
        }
        #expect(state.count == 0)
    }

    @Test("Unlimited validation makes one attempt without a deadline")
    func unlimited() async throws {
        let state = State()
        let (body, _) = try await UserInfoSafeRead.run(timeLimit: .infinity) { deadline in
            _ = state.call()
            #expect(deadline == .infinity)
            return Self.response()
        }
        #expect(body == Data("ok".utf8))
        #expect(state.count == 1)
    }

    @Test("Cancellation prevents starting or accepting a read", arguments: [false, true], [10.0, .infinity])
    func cancellation(duringAttempt: Bool, limit: TimeInterval) async {
        let state = State()
        let work = Task {
            if !duringAttempt { withUnsafeCurrentTask { $0?.cancel() } }
            return try await UserInfoSafeRead.run(timeLimit: limit) { _ in
                _ = state.call()
                withUnsafeCurrentTask { $0?.cancel() }
                return Self.response()
            }
        }
        await #expect(throws: CancellationError.self) { _ = try await work.value }
        #expect(state.count == (duringAttempt ? 1 : 0))
    }

    @Test("Each read has a distinct pool identity and no shared credentials or cache")
    func isolatedConfiguration() throws {
        let first = UserInfoSafeRead.makeConfiguration()
        let second = UserInfoSafeRead.makeConfiguration()
        let firstCache = try #require(first.urlCache)
        let secondCache = try #require(second.urlCache)
        #expect(firstCache !== secondCache)
        #expect(firstCache.memoryCapacity == 0)
        #expect(firstCache.diskCapacity == 0)
        #expect(first.httpCookieStorage == nil)
        #expect(first.urlCredentialStorage == nil)
        #expect(!first.httpShouldSetCookies)
        #expect(first.requestCachePolicy == .reloadIgnoringLocalCacheData)
    }

    @Test("Unsafe request shapes are rejected before transport",
          arguments: ["POST", "PUT", "DELETE", "stream", "body", "tool", "events"])
    func unsafeRequest(kind: String) async {
        var request = URLRequest(url: URL(string: "https://example.com/userinfo")!)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        switch kind {
        case "stream": request.httpBodyStream = InputStream(data: Data())
        case "body": request.httpBody = Data("x".utf8)
        case "tool": request.url = URL(string: "https://example.com/tools")!
        case "events": request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        default: request.httpMethod = kind
        }
        await #expect(throws: URLError.self) {
            _ = try await UserInfoSafeRead.data(for: request, timeLimit: 10)
        }
    }
}
#endif
