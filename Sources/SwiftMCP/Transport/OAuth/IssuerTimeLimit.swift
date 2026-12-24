//
//  IssuerTimeLimit.swift
//  SwiftMCP
//
//  How long the server waits for the authorization server.
//

#if Server
import Foundation

/// How many seconds a request to the issuer may take in total, from the connection
/// attempt to the last byte. After that it fails like one the issuer refuses. The limit for
/// what the validation of a token waits for is ``OAuthConfiguration/validationTimeLimit``.
///
/// Task-local so that a test can stall an issuer without waiting as long itself.
enum IssuerTimeLimit {
    /// The issuer's OpenID Connect configuration, which a server reads before it starts.
    @TaskLocal static var discovery: TimeInterval = 10

    /// A request forwarded with ``OAuthConfiguration/Mode/proxy``. It gets longer, because
    /// giving up on a token request can cost the client its sign-in: the issuer may have
    /// used up the authorization code or the refresh token by then.
    @TaskLocal static var forwarding: TimeInterval = 30
}
#endif
