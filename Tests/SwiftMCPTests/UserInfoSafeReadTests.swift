#if Server
import SwiftCross
import Testing
@testable import SwiftMCP

@Suite("Bounded userinfo read recovery")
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

    @Test("One stalled attempt retries within the original monotonic deadline")
    func stalledThenSuccess() async throws {
        let state = State()
        let (body, _) = try await UserInfoSafeRead.run(timeLimit: 10, now: { state.now() }, attempt: { window, _ in
            if state.call() == 1 {
                #expect(window.stallDeadline == 105)
                #expect(window.deadline == 110)
                state.advance(5)
                throw UserInfoSafeRead.Failure.stalled
            }
            #expect(window.stallDeadline == 110)
            #expect(window.deadline == 110)
            return Self.response()
        })
        #expect(body == Data("ok".utf8))
        #expect(state.count == 2)
    }

    @Test("Success and HTTP responses never retry", arguments: [200, 401, 429, 503])
    func httpResponse(status: Int) async throws {
        let state = State()
        _ = try await UserInfoSafeRead.run(timeLimit: 10) { _, progress in
            _ = state.call()
            progress.markResponse()
            return (Data(), HTTPURLResponse(url: URL(string: "https://example.com/userinfo")!,
                                           statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
        #expect(state.count == 1)
    }

    @Test("Headers or partial body forbid retry", arguments: [false, true])
    func partialResponse(bodyReceived: Bool) async {
        let state = State()
        await #expect(throws: URLError.self) {
            _ = try await UserInfoSafeRead.run(timeLimit: 10) { _, progress in
                _ = state.call()
                // Any response, including headers alone, closes the retry window.
                progress.markResponse()
                if bodyReceived { progress.markResponse() }
                throw UserInfoSafeRead.Failure.stalled
            }
        }
        #expect(state.count == 1)
    }

    @Test("Transport errors and cancellation are not stalls",
          arguments: [URLError.timedOut, .cancelled, .networkConnectionLost])
    func otherErrors(code: URLError.Code) async {
        let state = State()
        await #expect(throws: URLError.self) {
            _ = try await UserInfoSafeRead.run(timeLimit: 10) { _, _ in
                _ = state.call()
                throw URLError(code)
            }
        }
        #expect(state.count == 1)
    }

    @Test("No third attempt")
    func secondStall() async {
        let state = State()
        await #expect(throws: URLError.self) {
            _ = try await UserInfoSafeRead.run(timeLimit: 10) { _, _ in
                _ = state.call()
                throw UserInfoSafeRead.Failure.stalled
            }
        }
        #expect(state.count == 2)
    }

    @Test("Expiry before retry and late success are rejected", arguments: [false, true])
    func deadline(lateSuccess: Bool) async {
        let state = State()
        await #expect(throws: URLError.self) {
            _ = try await UserInfoSafeRead.run(timeLimit: 10, now: { state.now() }, attempt: { _, _ in
                _ = state.call()
                state.advance(10)
                if lateSuccess { return Self.response() }
                throw UserInfoSafeRead.Failure.stalled
            })
        }
        #expect(state.count == 1)
    }

    @Test("Expired budgets never start a request", arguments: [0.0, -1, -.infinity, .nan])
    func noBudget(limit: TimeInterval) async {
        let state = State()
        await #expect(throws: URLError.self) {
            _ = try await UserInfoSafeRead.run(timeLimit: limit) { _, _ in
                _ = state.call()
                return Self.response()
            }
        }
        #expect(state.count == 0)
    }

    @Test("Unlimited validation makes one attempt without a recovery deadline")
    func unlimited() async throws {
        let state = State()
        let (body, _) = try await UserInfoSafeRead.run(timeLimit: .infinity) { window, _ in
            _ = state.call()
            #expect(window.stallDeadline == .infinity)
            #expect(window.deadline == .infinity)
            return Self.response()
        }
        #expect(body == Data("ok".utf8))
        #expect(state.count == 1)
    }

    @Test("Unlimited validation never retries a stalled attempt")
    func unlimitedStall() async {
        let state = State()
        await #expect(throws: UserInfoSafeRead.Failure.self) {
            _ = try await UserInfoSafeRead.run(timeLimit: .infinity) { _, _ in
                _ = state.call()
                throw UserInfoSafeRead.Failure.stalled
            }
        }
        #expect(state.count == 1)
    }

    @Test("Cancellation prevents both the first attempt and a retry", arguments: [false, true])
    func cancellation(duringAttempt: Bool) async {
        let state = State()
        let work = Task {
            if !duringAttempt { withUnsafeCurrentTask { $0?.cancel() } }
            return try await UserInfoSafeRead.run(timeLimit: 10) { _, _ in
                _ = state.call()
                withUnsafeCurrentTask { $0?.cancel() }
                throw UserInfoSafeRead.Failure.stalled
            }
        }
        await #expect(throws: CancellationError.self) { _ = try await work.value }
        #expect(state.count == (duringAttempt ? 1 : 0))
    }

    @Test("A response arriving after abandonment cannot deliver a partial body")
    func lateHeaders() {
        let progress = UserInfoSafeRead.Progress()
        #expect(progress.abandonIfWaiting())
        #expect(!progress.markResponse())
        #expect(!progress.hasResponse)
    }

    @Test("Headers arriving before the stall timer prevent abandonment")
    func headersWin() {
        let progress = UserInfoSafeRead.Progress()
        #expect(progress.markResponse())
        #expect(!progress.abandonIfWaiting())
        #expect(progress.hasResponse)
    }

    @Test("Redirect callback records progress before refusing the redirect")
    func redirectHeaders() throws {
        let progress = UserInfoSafeRead.Progress()
        let delegate = NoRedirectDelegate { progress.markResponse() }
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let url = URL(string: "https://example.com/userinfo")!
        let task = session.dataTask(with: url)
        defer { task.cancel() }
        let response = try #require(HTTPURLResponse(url: url, statusCode: 302, httpVersion: nil,
                                                   headerFields: ["Location": "/target"]))
        delegate.urlSession(session, task: task, willPerformHTTPRedirection: response,
                            newRequest: URLRequest(url: url.appendingPathComponent("target"))) { request in
            #expect(request == nil)
            #expect(progress.hasResponse)
            #expect(!progress.abandonIfWaiting())
        }
    }

    @Test("Each attempt has a distinct pool identity and no shared credentials or cache")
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
