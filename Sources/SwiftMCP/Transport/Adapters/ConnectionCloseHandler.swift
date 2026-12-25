//
//  ConnectionCloseHandler.swift
//  SwiftMCP
//
//  Closes a connection after the response whose request asked for that.
//

#if Server
import NIOCore
import NIOHTTP1

/// Closes the connection after the response to a request that does not keep it: one with
/// `Connection: close`, or an HTTP/1.0 request without `Connection: keep-alive`.
///
/// RFC 9112, section 9.6, demands this. NIO leaves it to the server, but its parser accepts
/// no other request on such a connection. So a client that uses it again, as libcurl does
/// unless the response announces the close, would get an empty 400.
///
/// It's unchecked Sendable because its state is only used on the channel's event loop.
final class ConnectionCloseHandler: ChannelDuplexHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias InboundOut = HTTPServerRequestPart
    typealias OutboundIn = HTTPServerResponsePart
    typealias OutboundOut = HTTPServerResponsePart

    /// Whether the current request is the connection's last. The pipeline passes on the next
    /// request only after the response to this one.
    private var isLastRequest = false

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        if case .head(let head) = unwrapInboundIn(data) {
            isLastRequest = !head.isKeepAlive
        }
        context.fireChannelRead(data)
    }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        guard isLastRequest else {
            context.write(data, promise: promise)
            return
        }
        switch unwrapOutboundIn(data) {
        case .head(var head):
            head.headers.replaceOrAdd(name: "Connection", value: "close")
            context.write(wrapOutboundOut(.head(head)), promise: promise)
        case .body:
            context.write(data, promise: promise)
        case .end:
            let channel = context.channel
            let written = promise ?? context.eventLoop.makePromise()
            written.futureResult.whenComplete { _ in channel.close(promise: nil) }
            context.write(data, promise: written)
        }
    }
}
#endif
