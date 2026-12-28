#if Server && canImport(FoundationNetworking)
//
//  MCPWebhookTransport+FoundationSession.swift
//  SwiftMCP
//
//  Process-wide URLSessions and their task routers for webhook deliveries on
//  swift-corelibs-foundation (Linux, Android, Windows).
//

import Foundation
import SwiftCross

/// Process-wide sessions for webhook deliveries and callback verifications.
///
/// Each session runs one request at a time, so there are as many as ever ran at
/// once. They are kept forever, because releasing one aborts the process under
/// libcurl 8.11+ (see ``SharedFoundationSessions``). Foundation also targets
/// every session at a shared serial queue, so cancelling a DNS lookup can still
/// delay other sessions until the lookup ends.
///
/// Don't let a session run several requests at once: on Windows with Swift older
/// than 6.5 that can end the process. There curl 8.9.1 may close the connection of
/// a request that has just finished while Dispatch still watches its socket, if
/// others in the session finish at the same moment. With one request at a time it
/// only closes connections that nothing watches any more (#465).
internal enum WebhookFoundationSession {
    private struct Entry {
        let session: URLSession
        let router: WebhookSessionRouter
        var busy: Bool
    }

    private final class Pool: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [Entry] = []

        func acquire() -> (URLSession, WebhookSessionRouter) {
            lock.withLock {
                if let index = entries.firstIndex(where: { !$0.busy }) {
                    entries[index].busy = true
                    return (entries[index].session, entries[index].router)
                }
                let index = entries.count
                let router = WebhookSessionRouter { self.release(index) }
                let session = SharedFoundationSessions.makeIsolatedSession(delegate: router)
                entries.append(Entry(session: session, router: router, busy: true))
                return (session, router)
            }
        }

        private func release(_ index: Int) {
            lock.withLock { entries[index].busy = false }
        }

        var inFlightCount: Int {
            lock.withLock { entries.filter(\.busy).count }
        }
    }

    private static let pool = Pool()

    static func acquire() -> (URLSession, WebhookSessionRouter) { pool.acquire() }

    /// Includes cancelled tasks until Foundation reports completion.
    static var inFlightCount: Int { pool.inFlightCount }
}

/// Routes the `URLSessionDataDelegate` callbacks of one webhook session to the
/// per-task ``ResponseCollector`` and removes each entry on completion.
internal final class WebhookSessionRouter: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var collectors: [Int: ResponseCollector] = [:]
    private let didComplete: @Sendable () -> Void

    init(didComplete: @escaping @Sendable () -> Void) {
        self.didComplete = didComplete
    }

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
        didComplete()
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
