#if Server && canImport(FoundationNetworking)
//
//  MCPWebhookTransport+FoundationSession.swift
//  SwiftMCP
//
//  Process-wide URLSession and task router for webhook deliveries on
//  swift-corelibs-foundation (Linux, Android, Windows).
//

import Foundation
import SwiftCross

/// Process-wide session for webhook deliveries and callback verifications on
/// swift-corelibs-foundation, with a session-level delegate routing callbacks
/// to each task's ``ResponseCollector``.
///
/// Releasing a per-request `URLSession` with a pooled TLS connection aborts
/// under libcurl 8.11+ (swiftlang/swift-corelibs-foundation#5203), and
/// task-level delegates in swift-corelibs-foundation do not receive
/// `didReceive` or `didCompleteWithError` callbacks.
internal enum WebhookFoundationSession {
    static let router = WebhookSessionRouter()
    static let shared = SharedFoundationSessions.makeIsolatedSession(delegate: router)

    /// Number of webhook tasks currently tracked by the router. Exposed for tests.
    static var inFlightCount: Int { router.inFlightCount }
}

/// Routes `URLSessionDataDelegate` callbacks on the shared webhook session to
/// the per-task ``ResponseCollector`` and removes each entry on completion.
internal final class WebhookSessionRouter: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var collectors: [Int: ResponseCollector] = [:]

    var inFlightCount: Int { lock.withLock { collectors.count } }

    func register(_ collector: ResponseCollector, for task: URLSessionTask) {
        lock.withLock { collectors[task.taskIdentifier] = collector }
    }

    private func collector(for task: URLSessionTask) -> ResponseCollector? {
        lock.withLock { collectors[task.taskIdentifier] }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let collector = collector(for: dataTask) else {
            dataTask.cancel()
            completionHandler(.cancel)
            return
        }
        collector.urlSession(session, dataTask: dataTask, didReceive: response, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        collector(for: dataTask)?.urlSession(session, dataTask: dataTask, didReceive: data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let collector = lock.withLock({ collectors.removeValue(forKey: task.taskIdentifier) }) else { return }
        collector.urlSession(session, task: task, didCompleteWithError: error)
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
