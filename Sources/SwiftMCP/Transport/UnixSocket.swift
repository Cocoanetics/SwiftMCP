//
//  UnixSocket.swift
//  SwiftMCP
//
//  The POSIX plumbing both ends of a Unix-domain socket share: path validation,
//  `sockaddr_un`, and connecting. Core (no trait), because the server's
//  `UnixSocketTransport` and the client's `UnixSocketConnection` both use it, and
//  neither needs swift-nio for it.
//

#if !os(Windows)
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(Android)
import Android
#endif

enum UnixSocket {
    /// The longest path, in UTF-8 bytes, that fits `sun_path` with its terminating
    /// NUL: 103 on Apple platforms, 107 on Linux.
    static var maximumPathLength: Int {
        MemoryLayout.size(ofValue: sockaddr_un().sun_path) - 1
    }

    /// Throws ``UnixSocketError/pathTooLong(path:length:limit:)`` when `path` does
    /// not fit `sun_path`.
    static func validate(path: String) throws {
        let length = path.utf8.count
        guard length <= maximumPathLength else {
            throw UnixSocketError.pathTooLong(path: path, length: length, limit: maximumPathLength)
        }
    }

    /// Calls `body` with a `sockaddr_un` for `path`.
    static func withAddress<T>(
        path: String,
        _ body: (UnsafePointer<sockaddr>, socklen_t) throws -> T
    ) throws -> T {
        try validate(path: path)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        #if canImport(Darwin)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        #endif
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        return try withUnsafePointer(to: &address) { pointer in
            try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                try body(socketAddress, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }

    /// A new, unconnected stream socket that is closed on `exec` and, on Apple
    /// platforms, raises no `SIGPIPE` on a write to a closed peer.
    static func makeStreamSocket(path: String) throws -> Int32 {
        // On Glibc `SOCK_STREAM` is an enum; on Darwin, Bionic and Musl it is an Int32.
        #if canImport(Glibc)
        let descriptor = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        #endif
        guard descriptor >= 0 else {
            throw UnixSocketError.operationFailed(operation: "socket()", path: path, errno: errno)
        }
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        #if canImport(Darwin)
        var noSIGPIPE: Int32 = 1
        _ = setsockopt(
            descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSIGPIPE, socklen_t(MemoryLayout<Int32>.size)
        )
        #endif
        return descriptor
    }

    /// Connects a new socket to `path` and returns its descriptor. A connection
    /// refused, a missing file or a permission problem is
    /// ``UnixSocketError/connectionFailed(path:errno:)``.
    static func connect(path: String) throws -> Int32 {
        try validate(path: path)
        let descriptor = try makeStreamSocket(path: path)
        let result = try withAddress(path: path) { address, length in
            systemConnect(descriptor, address, length)
        }
        guard result == 0 else {
            let code = errno
            _ = close(descriptor)
            throw UnixSocketError.connectionFailed(path: path, errno: code)
        }
        return descriptor
    }

    /// What is at a path a server is about to listen on.
    enum Occupant: Equatable {
        /// Nothing.
        case none
        /// A socket file nobody listens on: left by a server that did not shut down.
        case staleSocket
        /// A socket another server is listening on.
        case listeningSocket
        /// A file that is not a socket.
        case notASocket
    }

    /// Looks at `path` without changing it: is it free, a stale socket, a live
    /// one, or not a socket at all? A live socket is one that accepts a connection
    /// (or would, once its backlog drains).
    static func occupant(of path: String) throws -> Occupant {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            if errno == ENOENT { return .none }
            throw UnixSocketError.operationFailed(operation: "lstat()", path: path, errno: errno)
        }
        guard (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFSOCK) else {
            return .notASocket
        }
        let descriptor = try makeStreamSocket(path: path)
        defer { _ = close(descriptor) }
        // Non-blocking, so a listener whose backlog is full answers at once
        // instead of holding this probe until it accepts.
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
        let result = try withAddress(path: path) { address, length in
            systemConnect(descriptor, address, length)
        }
        if result == 0 { return .listeningSocket }
        switch errno {
        case ECONNREFUSED:
            return .staleSocket
        case EAGAIN, EINPROGRESS, EALREADY:
            return .listeningSocket
        case ENOENT:
            return .none
        case let code:
            // EACCES and the like: somebody else's socket, which this process may
            // not judge, let alone remove.
            throw UnixSocketError.operationFailed(operation: "connect()", path: path, errno: code)
        }
    }
}

/// The C library `connect(2)`, outside the enum whose `connect(path:)` would
/// otherwise shadow it.
private func systemConnect(_ descriptor: Int32, _ address: UnsafePointer<sockaddr>, _ length: socklen_t) -> Int32 {
    connect(descriptor, address, length)
}
#endif
