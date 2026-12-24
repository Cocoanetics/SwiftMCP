//
//  IssuerTimeLimit.swift
//  SwiftMCP
//
//  How long the server waits for the authorization server.
//

#if Server
import Foundation

/// How many seconds a request to the issuer may take in total, from the connection
/// attempt to the last byte. After that it fails like one the issuer refuses.
///
/// Task-local so that a test can stall an issuer without waiting as long itself.
enum IssuerTimeLimit {
    /// Signing keys, introspection and user info. Authorizing a client's request waits for
    /// them, so an issuer that stalls has to fail it within seconds.
    @TaskLocal static var validation: TimeInterval = 5

    /// A request forwarded with ``OAuthConfiguration/Mode/proxy``. It gets longer, because
    /// giving up on a token request can cost the client its sign-in: the issuer may have
    /// used up the authorization code or the refresh token by then.
    @TaskLocal static var forwarding: TimeInterval = 30
}
#endif
