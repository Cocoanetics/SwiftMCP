//
//  SharedFoundationSessions.swift
//  SwiftMCP
//
//  Process-wide URLSessions for swift-corelibs-foundation (Linux, Android,
//  Windows), avoiding libcurl 8.11+ teardown aborts when a session is released.
//

#if canImport(FoundationNetworking)
import SwiftCross

/// Process-wide `URLSession`s for swift-corelibs-foundation.
///
/// Releasing a `URLSession` there aborts the process when the session still
/// holds a pooled TLS connection: with libcurl 8.11 or newer,
/// `_MultiHandle.deinit` runs `curl_multi_cleanup`, whose TLS shutdown
/// re-enters the handle that is being deinitialized ("_MultiHandle deallocated
/// with non-zero retain count", swiftlang/swift-corelibs-foundation#5203).
/// Invalidating first does not help, since invalidation never closes pooled
/// connections.
///
/// Callers therefore keep sessions for the process lifetime instead of creating
/// and releasing one per connection or per request.
enum SharedFoundationSessions {
    private struct Entry {
        let configuration: URLSessionConfiguration
        let session: URLSession
    }

    private final class Store: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [Entry] = []

        func session(for configuration: URLSessionConfiguration) -> URLSession {
            lock.withLock {
                if let existing = entries.first(where: { equivalent($0.configuration, configuration) }) {
                    return existing.session
                }
                // `copy()` returns `Any`; keep the caller's own object if the cast
                // ever failed rather than trapping.
                let snapshot = configuration.copy() as? URLSessionConfiguration ?? configuration
                let session = URLSession(configuration: snapshot)
                entries.append(Entry(configuration: snapshot, session: session))
                return session
            }
        }
    }

    private static let store = Store()

    /// Returns a process-wide session matching `configuration`, creating one at
    /// most once per distinct configuration.
    ///
    /// Cookie, credential and cache storages are matched by identity, so do not
    /// pass a fresh `.ephemeral` configuration on every request without clearing
    /// its storages.
    static func session(for configuration: URLSessionConfiguration) -> URLSession {
        store.session(for: configuration)
    }

    /// Creates one long-lived, isolated `URLSession` for server-side outbound
    /// requests on swift-corelibs-foundation.
    ///
    /// Cookies, caches and credentials are disabled so requests for different
    /// clients or subscriptions never share state, and the per-host connection
    /// limit is lifted (`0`, libcurl's unlimited setting) so stalled requests
    /// to one host do not block other requests to it.
    ///
    /// Callers must hold the returned session for the process lifetime and
    /// never invalidate or release it, except for the Windows Swift 6.1–6.4 webhook
    /// pool, whose curl version predates the pooled-TLS teardown fault.
    static func makeIsolatedSession(
        delegate: (any URLSessionDelegate)? = nil, delegateQueue: OperationQueue? = nil
    ) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpMaximumConnectionsPerHost = 0
        return URLSession(configuration: configuration, delegate: delegate, delegateQueue: delegateQueue)
    }

    private static func equivalent(_ lhs: URLSessionConfiguration, _ rhs: URLSessionConfiguration) -> Bool {
        lhs.identifier == rhs.identifier
            && lhs.requestCachePolicy == rhs.requestCachePolicy
            && lhs.timeoutIntervalForRequest.bitPattern == rhs.timeoutIntervalForRequest.bitPattern
            && lhs.timeoutIntervalForResource.bitPattern == rhs.timeoutIntervalForResource.bitPattern
            && lhs.networkServiceType == rhs.networkServiceType
            && lhs.allowsCellularAccess == rhs.allowsCellularAccess
            && lhs.isDiscretionary == rhs.isDiscretionary
            && lhs.httpShouldSetCookies == rhs.httpShouldSetCookies
            && lhs.httpCookieAcceptPolicy == rhs.httpCookieAcceptPolicy
            && lhs.httpMaximumConnectionsPerHost == rhs.httpMaximumConnectionsPerHost
            && lhs.httpCookieStorage === rhs.httpCookieStorage
            && lhs.urlCredentialStorage === rhs.urlCredentialStorage
            && lhs.urlCache === rhs.urlCache
            && sameClasses(lhs.protocolClasses, rhs.protocolClasses)
            && sameDictionary(lhs.httpAdditionalHeaders, rhs.httpAdditionalHeaders)
            && sameDictionary(lhs.connectionProxyDictionary, rhs.connectionProxyDictionary)
    }

    private static func sameClasses(_ lhs: [AnyClass]?, _ rhs: [AnyClass]?) -> Bool {
        (lhs ?? []).map(ObjectIdentifier.init) == (rhs ?? []).map(ObjectIdentifier.init)
    }

    private static func sameDictionary(_ lhs: [AnyHashable: Any]?, _ rhs: [AnyHashable: Any]?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): return true
        case let (lhs?, rhs?): return NSDictionary(dictionary: lhs).isEqual(to: rhs)
        default: return false
        }
    }
}
#endif
