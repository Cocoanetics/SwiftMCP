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
    private let lock = NSLock()
    private var quietUntil: TimeInterval = 0

    /// Logs `message`, unless another one was logged less than a minute before `now`. That is
    /// the system's uptime, because its clock can be set back.
    func log(_ message: String, now: TimeInterval) {
        let isDue = lock.withLock {
            guard now >= quietUntil else { return false }
            quietUntil = now + 60
            return true
        }
        if isDue { Logger(label: "com.cocoanetics.SwiftMCP.OAuth").warning("\(message)") }
    }
}
#endif
