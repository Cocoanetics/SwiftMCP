#if Server
import NIOCore
import NIOPosix
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

extension NIOHTTPServerAdapter {
    /// Bound both idle dead peers and unacknowledged writes. Outgoing
    /// notifications alone cannot prove that the client is still there.
    static func withKeepAlive(_ bootstrap: ServerBootstrap) -> ServerBootstrap {
        typealias Option = ChannelOptions.Types.SocketOption
        #if canImport(Darwin)
        return bootstrap
            .childChannelOption(Option(level: IPPROTO_TCP, name: TCP_KEEPALIVE), value: 60)
            .childChannelOption(Option(level: IPPROTO_TCP, name: TCP_KEEPINTVL), value: 15)
            .childChannelOption(Option(level: IPPROTO_TCP, name: TCP_KEEPCNT), value: 4)
            .childChannelOption(Option(level: IPPROTO_TCP, name: TCP_RXT_CONNDROPTIME), value: 120)
        #elseif canImport(Glibc)
        return bootstrap
            .childChannelOption(Option(level: CInt(IPPROTO_TCP), name: TCP_KEEPIDLE), value: 60)
            .childChannelOption(Option(level: CInt(IPPROTO_TCP), name: TCP_KEEPINTVL), value: 15)
            .childChannelOption(Option(level: CInt(IPPROTO_TCP), name: TCP_KEEPCNT), value: 4)
            .childChannelOption(Option(level: CInt(IPPROTO_TCP), name: TCP_USER_TIMEOUT), value: 120_000)
        #else
        return bootstrap
        #endif
    }
}
#endif
