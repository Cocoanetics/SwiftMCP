//
//  NIOHTTPBindFailure.swift
//  SwiftMCP
//
//  What a failed bind means, read from NIO's `IOError` without trapping on
//  Windows, where NIO reports it in the Winsock domain (#410).
//

#if Server
import Foundation
import NIOCore
#if os(Windows)
import WinSDK
#endif

extension NIOHTTPServerAdapter {
    /// Why a listener could not bind its address, as far as the adapter acts on it.
    enum BindFailure: Equatable {
        case addressInUse
        case noPermission
        case addressNotAvailable
        case other

        init(_ error: IOError) {
            #if os(Windows)
            // `errnoCode` is a `fatalError` outside the `errno` domain, NIO
            // reports a failed socket call on Windows in the Winsock domain,
            // and it offers no public access to the Winsock code. So, as a last
            // resort, this matches the error's public description against the
            // ones NIO gives the three codes. Both come from the same
            // `FormatMessageW` lookup, so they agree in any system language;
            // the empty reason keeps them matching should NIO put the reason
            // into a Winsock description.
            let description = error.description
            let failures: [(code: CInt, failure: BindFailure)] = [
                (CInt(WSAEADDRINUSE), .addressInUse),
                (CInt(WSAEACCES), .noPermission),
                (CInt(WSAEADDRNOTAVAIL), .addressNotAvailable)
            ]
            let match = failures.first { description.contains(IOError(winsock: $0.code, reason: "").description) }
            self = match?.failure ?? .other
            #else
            switch error.errnoCode {
            case EADDRINUSE:
                self = .addressInUse
            case EACCES:
                self = .noPermission
            case EADDRNOTAVAIL:
                self = .addressNotAvailable
            default:
                self = .other
            }
            #endif
        }
    }
}
#endif
