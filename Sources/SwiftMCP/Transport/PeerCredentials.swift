//
//  PeerCredentials.swift
//  SwiftMCP
//
//  Core, not behind the `Server` trait: `Session` carries them, and `Session`
//  compiles in every configuration.
//

import Foundation

/// The identity of the process at the other end of a Unix-domain socket, as the
/// kernel reported it when the connection was accepted.
///
/// ``UnixSocketTransport`` reads these once per connection — with
/// `LOCAL_PEERCRED` and `LOCAL_PEERPID` on Apple platforms, `SO_PEERCRED` on Linux
/// and Android — and stores them on the connection's ``Session``. A tool reads them
/// as ``Session/peerCredentials`` while it handles a request:
///
/// ```swift
/// @MCPTool
/// func rotateAPIKey() async throws -> String {
///     guard let peer = await Session.current?.peerCredentials, peer.uid == getuid() else {
///         throw PermissionDenied()   // not this user over the local socket
///     }
///     …
/// }
/// ```
///
/// The values come from the kernel, not from the client, so a client cannot claim
/// another user's identity. Sessions of every other transport (HTTP, TCP, stdio,
/// in-process) have no peer credentials, so `nil` means "did not come over the
/// Unix socket".
public struct PeerCredentials: Sendable, Hashable, CustomStringConvertible {
    /// The peer's effective user ID.
    public let uid: UInt32

    /// The peer's effective group ID.
    public let gid: UInt32

    /// The peer's process ID, where the platform reports one, else `nil`.
    ///
    /// A process ID names a process only while it runs: it can be reused once the
    /// peer exits. Use it for logging, not for authorization.
    public let pid: Int32?

    /// Creates peer credentials.
    ///
    /// ``UnixSocketTransport`` creates them from what the kernel reports; this
    /// initializer is for tests and for transports of your own.
    public init(uid: UInt32, gid: UInt32, pid: Int32?) {
        self.uid = uid
        self.gid = gid
        self.pid = pid
    }

    public var description: String {
        if let pid {
            return "uid=\(uid) gid=\(gid) pid=\(pid)"
        }
        return "uid=\(uid) gid=\(gid)"
    }
}

extension Session {
    /// Records the peer credentials the transport read for this session's connection.
    internal func setPeerCredentials(_ credentials: PeerCredentials?) {
        peerCredentials = credentials
    }
}
