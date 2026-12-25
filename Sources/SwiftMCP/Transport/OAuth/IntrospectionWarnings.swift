//
//  IntrospectionWarnings.swift
//  SwiftMCP
//
//  Says in the log why the issuer does not introspect tokens.
//

#if Server
import Foundation
import Logging

/// Logs failed introspections, at most one a minute: with a wrong secret every request of
/// every client fails.
///
/// A class, so that all copies of an ``OAuthConfiguration`` share the minute.
final class IntrospectionWarnings: @unchecked Sendable {
    private let uptime: @Sendable () -> TimeInterval
    private let lock = NSLock()
    private var quietUntil: TimeInterval = 0

    /// - Parameter uptime: Tells how long the system has been running. Unlike the time of day,
    ///   nobody can set that back.
    init(uptime: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.uptime = uptime
    }

    /// Logs `message`, unless another one was logged less than a minute ago.
    func log(_ message: String) {
        let isDue = lock.withLock {
            let now = uptime()
            guard now >= quietUntil else { return false }
            quietUntil = now + 60
            return true
        }
        if isDue { Logger(label: "com.cocoanetics.SwiftMCP.OAuth").warning("\(message)") }
    }
}
#endif
