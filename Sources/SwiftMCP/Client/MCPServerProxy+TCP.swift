#if Client
import SwiftCross

extension MCPServerProxy {
    /// Connects over TCP, directly or to a service found with Bonjour.
    internal func connectTCP(
        tcpConfig: MCPServerTcpConfig,
        clientName: String,
        clientVersion: String
    ) async throws {
        sessionID = UUID().uuidString
        let resolvedConfig = resolveTcpConfig(tcpConfig)
        let transport = try await makeTCPTransport(resolvedConfig)
        await startLinePeer(transport: transport)
        try await establishConnection(clientName: clientName, clientVersion: clientVersion)
    }

    /// Builds the line transport for a TCP connection. A direct host:port uses
    /// JSONFoundation's POSIX-socket ``TCPClientTransport`` (no Network framework,
    /// so it works on Linux too); Bonjour discovery stays on the Network-framework
    /// ``TCPConnection``, wrapped onto the shared transport seam.
    private func makeTCPTransport(
        _ config: MCPServerTcpConfig
    ) async throws -> any JSONRPCMessageTransport {
        switch config.endpoint {
        case .direct(let host, let port):
            #if os(Windows)
                throw MCPServerProxyError.unsupportedPlatform(
                    "Direct TCP connections are not supported on this platform."
                )
            #else
                // `TCPClientTransport.init` blocks while it resolves and connects,
                // so run it off the actor to avoid stalling the proxy.
                return try await Task.detached {
                    try TCPClientTransport(host: host, port: port, framing: LineFraming())
                }.value
            #endif
        case .bonjour:
            #if canImport(Network)
                let connection = TCPConnection(config: config)
                try await connection.start()
                return LineConnectionTransport(connection: connection)
            #else
                throw MCPServerProxyError.unsupportedPlatform(
                    "Bonjour TCP discovery requires the Network framework."
                )
            #endif
        }
    }

    /// Fills in the proxy's configured service name for a nameless Bonjour config,
    /// turning an ambiguous browse into a direct lookup.
    internal func resolveTcpConfig(_ config: MCPServerTcpConfig) -> MCPServerTcpConfig {
        guard case .bonjour(let instanceName) = config.endpoint,
              instanceName == nil,
              let service else {
            return config
        }
        return MCPServerTcpConfig(
            instanceName: service,
            scope: config.scope,
            timeout: config.timeout,
            preferIPv4: config.preferIPv4
        )
    }
}
#endif
