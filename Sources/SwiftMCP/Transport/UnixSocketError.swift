//
//  UnixSocketError.swift
//  SwiftMCP
//
//  Shared by the server's `UnixSocketTransport` and the client's `.unix` config,
//  so it lives in the core, outside both traits.
//

import Foundation

/// Errors from listening on, or connecting to, a Unix-domain socket.
public enum UnixSocketError: Error, LocalizedError, Equatable, Sendable {
    /// The path does not fit the platform's `sockaddr_un.sun_path`.
    ///
    /// `limit` is the longest path in bytes (UTF-8) that fits with its terminating
    /// NUL: 103 on Apple platforms, 107 on Linux.
    case pathTooLong(path: String, length: Int, limit: Int)

    /// Another server is listening on the path. The transport leaves its socket alone.
    case addressInUse(path: String)

    /// Something other than a socket exists at the path. The transport does not
    /// delete it.
    case notASocket(path: String)

    /// The client could not connect: nothing listening (`ECONNREFUSED`), no socket
    /// file (`ENOENT`), or no permission (`EACCES`), say.
    case connectionFailed(path: String, errno: Int32)

    /// A system call on the socket failed.
    case operationFailed(operation: String, path: String, errno: Int32)

    /// Unix-domain sockets are not supported on this platform.
    case unsupportedPlatform

    public var errorDescription: String? {
        switch self {
        case .pathTooLong(let path, let length, let limit):
            return "The Unix socket path \(path) is \(length) bytes long; "
                + "this platform allows at most \(limit) bytes."
        case .addressInUse(let path):
            return "Another server is already listening on the Unix socket \(path)."
        case .notASocket(let path):
            return "\(path) exists and is not a Unix socket; refusing to replace it."
        case .connectionFailed(let path, let code):
            return "Could not connect to the Unix socket \(path): \(Self.describe(code))."
        case .operationFailed(let operation, let path, let code):
            return "\(operation) failed for the Unix socket \(path): \(Self.describe(code))."
        case .unsupportedPlatform:
            return "Unix-domain sockets are not supported on this platform."
        }
    }

    private static func describe(_ code: Int32) -> String {
        #if os(Windows)
        return "errno \(code)"
        #else
        return "\(String(cString: strerror(code))) (errno \(code))"
        #endif
    }
}
