#if Server
import NIOCore
import NIOPosix
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

extension NIOHTTPServerAdapter {
    /// Bound both idle dead peers and unacknowledged writes. Outgoing
    /// notifications alone cannot prove that the client is still there.
    static func withKeepAlive(_ bootstrap: ServerBootstrap) -> ServerBootstrap {
        #if canImport(Darwin)
        return bootstrap
            .childChannelOption(tcp(TCP_KEEPALIVE), value: 60)
            .childChannelOption(tcp(TCP_KEEPINTVL), value: 15)
            .childChannelOption(tcp(TCP_KEEPCNT), value: 4)
            .childChannelOption(tcp(TCP_RXT_CONNDROPTIME), value: 120)
        #elseif canImport(Glibc) || canImport(Musl)
        // The TCP_* option names are plain Int32 macros on both glibc and the
        // Static Linux SDK's musl, so one spelling compiles on either.
        return bootstrap
            .childChannelOption(tcp(TCP_KEEPIDLE), value: 60)
            .childChannelOption(tcp(TCP_KEEPINTVL), value: 15)
            .childChannelOption(tcp(TCP_KEEPCNT), value: 4)
            .childChannelOption(tcp(TCP_USER_TIMEOUT), value: 120_000)
        #else
        return bootstrap
        #endif
    }

    private static func tcp(_ name: CInt) -> ChannelOptions.Types.SocketOption {
        ChannelOptions.tcpOption(NIOBSDSocket.Option(rawValue: name))
    }
}
#endif
