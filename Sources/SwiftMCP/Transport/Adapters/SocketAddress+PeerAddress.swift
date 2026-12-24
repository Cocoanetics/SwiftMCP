//
//  SocketAddress+PeerAddress.swift
//  SwiftMCP
//
//  How the NIO adapter names the peer of a connection to server code.
//

#if Server
import NIOCore

extension SocketAddress {
    /// The numeric IP address, `nil` for a Unix socket. An IPv4 peer of an IPv6
    /// listener arrives as `::ffff:127.0.0.1`; it is given as `127.0.0.1`, so that
    /// checks against a proxy's address do not depend on how the server listens.
    var peerAddress: String? {
        let mappedPrefix = "::ffff:"
        guard let ipAddress, ipAddress.hasPrefix(mappedPrefix), ipAddress.contains(".") else {
            return self.ipAddress
        }
        return String(ipAddress.dropFirst(mappedPrefix.count))
    }
}
#endif
