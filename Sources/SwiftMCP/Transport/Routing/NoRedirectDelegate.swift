#if Server
import SwiftCross

// MARK: - URLSession Delegate

/// A URLSession delegate that prevents automatic redirect following,
/// allowing the proxy to return redirect responses to the client.
final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let didReceiveRedirect: (@Sendable () -> Void)?

    init(didReceiveRedirect: (@Sendable () -> Void)? = nil) {
        self.didReceiveRedirect = didReceiveRedirect
        super.init()
    }

	func urlSession(
		_ session: URLSession,
		task: URLSessionTask,
		willPerformHTTPRedirection response: HTTPURLResponse,
		newRequest request: URLRequest,
		completionHandler: @escaping (URLRequest?) -> Void
	) {
		didReceiveRedirect?()
		completionHandler(nil) // Don't follow redirects
	}
}
#endif
