#if Server
//
//  MCPWebhookTransport.swift
//  SwiftMCP
//
//  HTTP transport and DNS resolution used by webhook delivery.
//

import Foundation
import SwiftCross
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(Android)
import Android
#elseif canImport(Bionic)
import Bionic
#elseif os(Windows)
import WinSDK
#endif

/// Sends one signed webhook POST. Implementations must not follow redirects.
public protocol MCPWebhookTransport: Sendable {
    /// Sends a delivery POST. Only the response head is needed.
    func post(url: URL, headers: [String: String], body: Data, timeout: TimeInterval) async throws -> MCPWebhookResponse

    /// Sends a callback verification POST and reads at most `maxResponseBytes`
    /// of the response body into ``MCPWebhookResponse/body``, which must hold
    /// the echoed challenge.
    ///
    /// The default implementation sends a head-only ``post(url:headers:body:timeout:)``
    /// and returns no body, so verification through a transport that does not
    /// implement this always fails with `challenge_failed`.
    func post(
        url: URL, headers: [String: String], body: Data, timeout: TimeInterval, maxResponseBytes: Int
    ) async throws -> MCPWebhookResponse
}

extension MCPWebhookTransport {
    public func post(
        url: URL, headers: [String: String], body: Data, timeout: TimeInterval, maxResponseBytes: Int
    ) async throws -> MCPWebhookResponse {
        try await post(url: url, headers: headers, body: body, timeout: timeout)
    }
}

/// Default transport: `URLSession` with redirects refused, so a 3xx surfaces as a
/// response instead of leading the request to an unvetted host.
///
/// `URLSession` cannot pin the connection to the addresses the policy vetted, so
/// the engine resolves and checks the host immediately before every attempt;
/// DNS caches and reused connections can outlive that check, so the connected
/// address may differ from the most recently vetted addresses.
public struct URLSessionWebhookTransport: MCPWebhookTransport {
    public init() {}

    public func post(
        url: URL, headers: [String: String], body: Data, timeout: TimeInterval
    ) async throws -> MCPWebhookResponse {
        try await send(url: url, headers: headers, body: body, timeout: timeout, bodyLimit: nil)
    }

    public func post(
        url: URL, headers: [String: String], body: Data, timeout: TimeInterval, maxResponseBytes: Int
    ) async throws -> MCPWebhookResponse {
        try await send(url: url, headers: headers, body: body, timeout: timeout, bodyLimit: max(0, maxResponseBytes))
    }

    /// Sends the POST; reads up to `bodyLimit` bytes of the response body, or
    /// stops at the head when it is `nil`.
    private func send(
        url: URL, headers: [String: String], body: Data, timeout: TimeInterval, bodyLimit: Int?
    ) async throws -> MCPWebhookResponse {
        guard timeout > 0 else { throw URLError(.timedOut) }
        #if canImport(FoundationNetworking)
        let deadline = ContinuousClock.now.advanced(by: .seconds(min(timeout, 31_536_000)))
        #endif

        // libcurl's sigpipe_restore writes back the disposition it saved.
        // Set SIG_IGN first. This does not block SIGPIPE on this thread.
        POSIXSignalShield.ignoreSIGPIPE()
        let request = Self.makeRequest(url: url, headers: headers, body: body, timeout: timeout)

        let collector = ResponseCollector(bodyLimit: bodyLimit)
        #if canImport(FoundationNetworking)
        let (session, router) = try await WebhookFoundationSession.acquire(for: url, before: deadline)
        let task = session.dataTask(with: request)
        router.register(collector, for: task)
        #else
        let configuration = URLSessionConfiguration.ephemeral
        let safeTimeout = Self.safeRequestTimeout(timeout)
        configuration.timeoutIntervalForRequest = safeTimeout
        configuration.timeoutIntervalForResource = safeTimeout
        configuration.httpShouldSetCookies = false
        let session = URLSession(configuration: configuration, delegate: collector, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.dataTask(with: request)
        #endif

        // Enforce a wall-clock limit over the whole request: in FoundationNetworking
        // `timeoutIntervalForResource` has no effect, so a trickling receiver would
        // otherwise hold up `emit` or callback verification indefinitely.
        let timer = Task {
            #if os(Windows) && compiler(>=6.4) && compiler(<6.5)
            try await Task.sleep(until: deadline, clock: .continuous)
            #else
            try await Task.sleep(nanoseconds: Self.timeLimitNanoseconds(timeout))
            #endif
            collector.finish(.failure(URLError(.timedOut, userInfo: [
                NSLocalizedDescriptionKey: "No complete response within \(timeout) seconds"
            ])), cancelTask: true)
        }
        defer { timer.cancel() }

        let (http, responseBody): (HTTPURLResponse, Data?) = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard collector.install(continuation, task: task) else {
                    task.cancel()
                    return
                }
                task.resume()
                if collector.isFinished {
                    task.cancel()
                }
            }
        } onCancel: {
            collector.finish(.failure(CancellationError()), cancelTask: true)
        }
        let retryAfter = Self.parseRetryAfter(http.value(forHTTPHeaderField: "Retry-After"))
        return MCPWebhookResponse(statusCode: http.statusCode, retryAfter: retryAfter, body: responseBody)
    }

    /// Builds the POST for a delivery that may take `timeout` seconds.
    static func makeRequest(url: URL, headers: [String: String], body: Data, timeout: TimeInterval) -> URLRequest {
        #if canImport(FoundationNetworking)
        // Only the timer in `send` may end the request. If the request's own limit
        // ran out at the same moment, Foundation could complete the task while it
        // is being cancelled and then trap, because the task is no longer registered.
        let requestTimeout = safeRequestTimeout(timeout) + 60
        #else
        let requestTimeout = safeRequestTimeout(timeout)
        #endif
        var request = URLRequest(url: url, timeoutInterval: requestTimeout)
        request.httpMethod = "POST"
        request.httpBody = body
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        #if canImport(FoundationNetworking)
        // Ask compliant HTTP/1.1 receivers to close the connection after this
        // attempt. HTTP/2 pooling and libcurl DNS caching can still reuse an
        // earlier address; this header does not pin the vetted addresses.
        request.setValue("close", forHTTPHeaderField: "Connection")
        #endif
        return request
    }

    /// Clamps `timeout` to a finite positive value safe for `URLRequest` and
    /// swift-corelibs-foundation's `Int(timeout) * 1000` libcurl conversion.
    private static func safeRequestTimeout(_ timeout: TimeInterval) -> TimeInterval {
        let maxSafe: TimeInterval = 31_536_000
        guard timeout.isFinite else { return maxSafe }
        return max(1, min(timeout, maxSafe))
    }

    /// Wall-clock deadline in nanoseconds, bounded so the `UInt64` conversion
    /// cannot overflow for negative, `.nan` or `.infinity` inputs.
    private static func timeLimitNanoseconds(_ timeout: TimeInterval) -> UInt64 {
        UInt64(max(0, min(timeout, 31_536_000)) * 1_000_000_000)
    }

    /// Parses `Retry-After` in its delay-seconds or HTTP-date form, as seconds from `now`.
    static func parseRetryAfter(_ value: String?, now: Date = Date()) -> TimeInterval? {
        guard let value = value?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
        if let seconds = TimeInterval(value) { return max(0, seconds) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: value).map { max(0, $0.timeIntervalSince(now)) }
    }
}

/// Resolves a request with its response head and, without a body limit, cancels
/// the transfer there, so a subscriber-controlled endpoint cannot make the server
/// buffer its response body. With a limit it keeps at most that many body bytes
/// and cancels once it has them. Redirects are refused.
internal final class ResponseCollector: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<(HTTPURLResponse, Data?), Error>?
    private var pendingResult: Result<(HTTPURLResponse, Data?), Error>?
    private var task: URLSessionTask?
    private let bodyLimit: Int?
    private var response: HTTPURLResponse?
    private var body = Data()
    private var finished = false

    init(bodyLimit: Int?) {
        self.bodyLimit = bodyLimit
    }

    var isFinished: Bool { lock.withLock { finished } }

    /// Installs `continuation` and records `task`. Returns `true` when the
    /// caller should register and resume `task`, or `false` if the request was
    /// already cancelled or timed out (in which case `continuation` is resumed
    /// immediately).
    func install(_ continuation: CheckedContinuation<(HTTPURLResponse, Data?), Error>, task: URLSessionTask) -> Bool {
        let ready: Result<(HTTPURLResponse, Data?), Error>? = lock.withLock {
            if let pendingResult {
                self.pendingResult = nil
                return pendingResult
            }
            self.continuation = continuation
            self.task = task
            return nil
        }
        if let ready {
            continuation.resume(with: ready)
            return false
        }
        return true
    }

    func finish(_ result: Result<(HTTPURLResponse, Data?), Error>, cancelTask: Bool = false) {
        let (waiting, activeTask): (CheckedContinuation<(HTTPURLResponse, Data?), Error>?, URLSessionTask?) =
            lock.withLock {
                guard !finished else { return (nil, nil) }
                finished = true
                let activeTask = cancelTask ? task : nil
                if let continuation {
                    self.continuation = nil
                    return (continuation, activeTask)
                }
                pendingResult = result
                return (nil, activeTask)
            }
        waiting?.resume(with: result)
        activeTask?.cancel()
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            dataTask.cancel()
            completionHandler(.cancel)
            return
        }
        lock.withLock { self.response = http }
        guard let bodyLimit, bodyLimit > 0 else {
            finish(.success((http, bodyLimit == nil ? nil : Data())))
            // swift-corelibs-foundation ignores `completionHandler(.cancel)` on
            // streaming responses, so explicitly cancel the task to stop endless
            // answers and close the socket promptly.
            dataTask.cancel()
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let complete: (HTTPURLResponse, Data)? = lock.withLock {
            guard !finished, let response, let bodyLimit else { return nil }
            body.append(data.prefix(bodyLimit - body.count))
            guard body.count >= bodyLimit else { return nil }
            return (response, body)
        }
        if let (response, collected) = complete {
            finish(.success((response, collected)))
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let outcome: Result<(HTTPURLResponse, Data?), Error>? = lock.withLock {
            guard !finished else { return nil }
            guard let response else {
                return .failure(error ?? URLError(.badServerResponse))
            }
            if bodyLimit == nil {
                return .success((response, nil))
            } else if let error {
                // A body read cut short (for example by the timeout) is a failure, not an empty echo.
                return .failure(error)
            } else {
                return .success((response, body))
            }
        }
        if let outcome {
            finish(outcome)
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

#if os(Windows)
private typealias AddressInfo = ADDRINFOA
private typealias TextLength = Int

/// Winsock has to be started once per process before the first call; it stays up until the process ends.
private let winsockStartup: Int32 = {
    var data = WSADATA()
    return WSAStartup(0x0202, &data)
}()
#else
private typealias AddressInfo = addrinfo
private typealias TextLength = socklen_t
#endif

extension WebhookURLPolicy {
    /// Resolves a host with `getaddrinfo` to numeric address strings (IPv4 and IPv6).
    public static let systemResolver: Resolver = { host in
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                #if os(Windows)
                guard winsockStartup == 0 else {
                    continuation.resume(throwing: WebhookURLPolicyError.resolutionFailed(host))
                    return
                }
                #endif
                var hints = AddressInfo()
                hints.ai_family = AF_UNSPEC
                var list: UnsafeMutablePointer<AddressInfo>?
                let status = getaddrinfo(host, nil, &hints, &list)
                guard status == 0, let first = list else {
                    continuation.resume(throwing: WebhookURLPolicyError.resolutionFailed(host))
                    return
                }
                defer { freeaddrinfo(list) }

                var addresses: [String] = []
                var cursor: UnsafeMutablePointer<AddressInfo>? = first
                while let entry = cursor {
                    // Of inet_ntop only the length's type differs by platform, of getnameinfo more.
                    var buffer = [CChar](repeating: 0, count: 64)
                    var text: String?
                    if let address = entry.pointee.ai_addr {
                        if entry.pointee.ai_family == AF_INET {
                            var source = UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_in.self)
                                .pointee.sin_addr
                            if inet_ntop(AF_INET, &source, &buffer, TextLength(buffer.count)) != nil {
                                let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
                                text = String(bytes: bytes, encoding: .utf8)
                            }
                        } else if entry.pointee.ai_family == AF_INET6 {
                            var source = UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_in6.self)
                                .pointee.sin6_addr
                            if inet_ntop(AF_INET6, &source, &buffer, TextLength(buffer.count)) != nil {
                                let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
                                text = String(bytes: bytes, encoding: .utf8)
                            }
                        }
                    }
                    if let text, !addresses.contains(text) { addresses.append(text) }
                    cursor = entry.pointee.ai_next
                }
                continuation.resume(returning: addresses)
            }
        }
    }
}
#endif
