//
//  ProcessDeathDiagnostics.swift
//  SwiftMCP
//
//  One Android stderr line naming the SIGPIPE disposition when the suite
//  starts. The product shield installs SIG_IGN from a constructor; this
//  confirms that survived until the tests began. It is ordinary code, not a
//  signal handler, and it does nothing on other platforms.
//

#if Server
#if os(Android)
import Android
@testable import SwiftMCP
#endif

enum ProcessDeathDiagnostics {
    #if os(Android)
    private static let installed: Bool = {
        let state = POSIXSignalShield.sigpipeDisposition()
        let name: String
        switch state {
        case 0: name = "SIG_DFL"
        case 1: name = "SIG_IGN"
        case -1: name = "unreadable"
        default: name = "other"
        }
        let line = "[death-diag] SIGPIPE disposition at test start: \(name)\n"
        line.withCString { _ = write(2, $0, strlen($0)) }
        return true
    }()

    /// Prints the disposition once per process. Later calls do nothing.
    static func install() { _ = installed }
    #else
    static func install() {}
    #endif
}
#endif
