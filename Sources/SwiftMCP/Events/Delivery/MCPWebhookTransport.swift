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
/// a rebinding window of that length remains.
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
        // libcurl's sigpipe_restore writes back the disposition it saved.
        // Set SIG_IGN first. This does not block SIGPIPE on this thread.
        POSIXSignalShield.ignoreSIGPIPE()
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.httpBody = body
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.httpShouldSetCookies = false
        let collector = ResponseCollector(bodyLimit: bodyLimit)
        let session = URLSession(configuration: configuration, delegate: collector, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        let task = session.dataTask(with: request)
        let (http, responseBody): (HTTPURLResponse, Data?) = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                collector.continuation = continuation
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
        let retryAfter = Self.parseRetryAfter(http.value(forHTTPHeaderField: "Retry-After"))
        return MCPWebhookResponse(statusCode: http.statusCode, retryAfter: retryAfter, body: responseBody)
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
private final class ResponseCollector: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    var continuation: CheckedContinuation<(HTTPURLResponse, Data?), Error>?
    private let bodyLimit: Int?
    private var response: HTTPURLResponse?
    private var body = Data()
    private var finished = false

    init(bodyLimit: Int?) {
        self.bodyLimit = bodyLimit
    }

    private func finish(_ result: Result<(HTTPURLResponse, Data?), Error>) {
        guard !finished else { return }
        finished = true
        continuation?.resume(with: result)
        continuation = nil
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            return
        }
        self.response = http
        guard let bodyLimit, bodyLimit > 0 else {
            finish(.success((http, bodyLimit == nil ? nil : Data())))
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let response, let bodyLimit else { return }
        body.append(data.prefix(bodyLimit - body.count))
        if body.count >= bodyLimit {
            finish(.success((response, body)))
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let response else {
            finish(.failure(error ?? URLError(.badServerResponse)))
            return
        }
        if bodyLimit == nil {
            finish(.success((response, nil)))
        } else if let error {
            // A body read cut short (for example by the timeout) is a failure, not an empty echo.
            finish(.failure(error))
        } else {
            finish(.success((response, body)))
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
#endif

#if Server && (canImport(Darwin) || canImport(Glibc) || canImport(Musl) || canImport(Android) || canImport(Bionic))
extension WebhookURLPolicy {
    /// Resolves a host with `getaddrinfo` to numeric address strings (IPv4 and IPv6).
    public static let systemResolver: Resolver = { host in
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                var hints = addrinfo()
                hints.ai_family = AF_UNSPEC
                var list: UnsafeMutablePointer<addrinfo>?
                let status = getaddrinfo(host, nil, &hints, &list)
                guard status == 0, let first = list else {
                    continuation.resume(throwing: WebhookURLPolicyError.resolutionFailed(host))
                    return
                }
                defer { freeaddrinfo(list) }

                var addresses: [String] = []
                var cursor: UnsafeMutablePointer<addrinfo>? = first
                while let entry = cursor {
                    // inet_ntop has the same signature everywhere, unlike getnameinfo's buffer length.
                    var buffer = [CChar](repeating: 0, count: 64)
                    var text: String?
                    if let address = entry.pointee.ai_addr {
                        if entry.pointee.ai_family == AF_INET {
                            var source = UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_in.self)
                                .pointee.sin_addr
                            if inet_ntop(AF_INET, &source, &buffer, socklen_t(buffer.count)) != nil {
                                let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
                                text = String(bytes: bytes, encoding: .utf8)
                            }
                        } else if entry.pointee.ai_family == AF_INET6 {
                            var source = UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_in6.self)
                                .pointee.sin6_addr
                            if inet_ntop(AF_INET6, &source, &buffer, socklen_t(buffer.count)) != nil {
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
#elseif Server
extension WebhookURLPolicy {
    public static let systemResolver: Resolver = { host in throw WebhookURLPolicyError.resolutionFailed(host) }
}
#endif
