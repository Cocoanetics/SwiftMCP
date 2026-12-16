#if Client
import Foundation

extension MCPServerProxy {
    /// Connects over a Unix-domain socket: a POSIX-socket connection (no Network
    /// framework, no swift-nio) driven by the same line peer as stdio and TCP.
    internal func connectUnix(
        _ config: MCPServerUnixConfig,
        clientName: String,
        clientVersion: String
    ) async throws {
        #if os(Windows)
            throw MCPServerProxyError.unsupportedPlatform(
                "Unix-domain socket connections are not supported on this platform."
            )
        #else
            sessionID = UUID().uuidString
            let connection = UnixSocketClientConnection(path: config.path)
            try await connection.start()
            await startLinePeer(transport: LineConnectionTransport(connection: connection))
            try await establishConnection(clientName: clientName, clientVersion: clientVersion)
        #endif
    }
}
#endif
