#if Server
import Foundation
import SwiftCross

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

#endif
