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

/// Serial webhook sessions. Windows Swift 6.1–6.4 uses origin-bound, bounded sessions
/// with callback-ordered retirement (#494). Other FoundationNetworking platforms
/// retain the historical process-lifetime pool because newer curl versions have
/// a separate pooled-TLS teardown fault; see `SharedFoundationSessions`.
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
                let router = WebhookSessionRouter(didComplete: { self.release(index) })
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

    // Swift 6.1–6.4 Windows ships the affected curl 8.9.1. Do not extend this
    // selector to toolchains with the separate pooled-TLS teardown fault.
    #if os(Windows) && compiler(<6.5)
    static let originPool: WebhookOriginSessionPool<OriginSession> = .init(make: { id in
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let router = WebhookSessionRouter(didComplete: {
            queue.addOperation { originPool.release(id) }
        }, didInvalidate: {
            queue.addOperation { originPool.didInvalidate(id) }
        })
        let session = SharedFoundationSessions.makeIsolatedSession(delegate: router, delegateQueue: queue)
        return OriginSession(id: id, session: session, router: router)
    }, invalidate: { entry in
        entry.session.finishTasksAndInvalidate()
    })

    static func reserve(
        for url: URL, before deadline: WebhookAdmissionDeadline
    ) async throws -> WebhookFoundationLease {
        let entry = try await originPool.acquire(for: WebhookOrigin(url), before: deadline)
        return WebhookFoundationLease(session: entry.session, router: entry.router, deadline: deadline) {
            originPool.release(entry.id)
        }
    }

    struct OriginSession: Sendable {
        let id: UUID
        let session: URLSession
        let router: WebhookSessionRouter
    }
    #endif

    static func acquire(
        for url: URL, before deadline: WebhookAdmissionDeadline
    ) async throws -> (URLSession, WebhookSessionRouter) {
        #if os(Windows) && compiler(<6.5)
        let entry = try await originPool.acquire(for: WebhookOrigin(url), before: deadline)
        return (entry.session, entry.router)
        #else
        return pool.acquire()
        #endif
    }

    /// Includes cancelled tasks until Foundation reports completion.
    static var inFlightCount: Int {
        #if os(Windows) && compiler(<6.5)
        originPool.inFlightCount
        #else
        pool.inFlightCount
        #endif
    }
}

/// Routes the `URLSessionDataDelegate` callbacks of one webhook session to the
/// per-task ``ResponseCollector`` and removes each entry on completion.
internal final class WebhookSessionRouter: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var collectors: [Int: ResponseCollector] = [:]
    private let didComplete: @Sendable () -> Void

    private let didInvalidate: @Sendable () -> Void

    init(didComplete: @escaping @Sendable () -> Void,
         didInvalidate: @escaping @Sendable () -> Void = {}) {
        self.didComplete = didComplete
        self.didInvalidate = didInvalidate
    }

    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: Error?) {
        didInvalidate()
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
/// Owns an unused reservation until a task takes it or preparation aborts.
internal final class WebhookFoundationLease: @unchecked Sendable {
    let deadline: WebhookAdmissionDeadline
    private let session: URLSession
    private let router: WebhookSessionRouter
    private let release: @Sendable () -> Void
    private let lock = NSLock()
    private var consumed = false

    init(session: URLSession, router: WebhookSessionRouter, deadline: WebhookAdmissionDeadline,
         release: @escaping @Sendable () -> Void) {
        self.session = session
        self.router = router
        self.deadline = deadline
        self.release = release
    }

    func take() throws -> (URLSession, WebhookSessionRouter) {
        try Task.checkCancellation()
        return try lock.withLock {
            guard !consumed, !deadline.hasExpired else { throw MCPWebhookAdmissionError.capacityUnavailable }
            consumed = true
            return (session, router)
        }
    }

    deinit { if !consumed { release() } }
}

#endif
