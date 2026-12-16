#if Client
import Foundation

/// Configuration for connecting to an MCP server over a Unix-domain socket, such as
/// one served by ``UnixSocketTransport``.
///
/// ```swift
/// let proxy = MCPServerProxy(config: .unix(config: MCPServerUnixConfig(path: socketPath)))
/// try await proxy.connect()
/// ```
///
/// The connection speaks newline-delimited JSON-RPC, as the TCP transport does, so
/// everything a line connection carries works the same: tool calls, notifications,
/// and the base `_meta` of ``MCPServerProxy/meta`` (an access token, say) on every
/// request. The server learns the client's user ID from the kernel, not from
/// anything the client sends.
public struct MCPServerUnixConfig: Sendable, Hashable {
    /// The filesystem path of the server's socket.
    public let path: String

    /// Creates a configuration for the socket at `path`.
    public init(path: String) {
        self.path = path
    }
}
#endif
