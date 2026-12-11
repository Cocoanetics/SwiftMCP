//
//  StreamingPeerClosureHandler.swift
//  SwiftMCP
//
//  Keeps a streaming response's connection readable so the peer's FIN or RST
//  closes the channel, which cancels the response task (#339).
//

#if Server
import NIOCore

/// Sent as a user outbound event by `NIOHTTPChannelHandler` once a streaming
/// response has started and its request is complete; consumed by
/// ``StreamingPeerClosureHandler``.
struct StreamingResponseStarted: Sendable {}

/// Sits at the head of the pipeline, below `HTTPServerPipelineHandler`.
///
/// While a response is pending, the pipeline handler swallows every `read()`
/// so a pipelined request cannot overtake it. On Darwin NIO learns of EOF or a
/// reset only by reading (it registers no early-EOF filter there), so a quiet
/// streaming response would never see its client leave: the channel stays
/// open and the response task is never cancelled. Once a stream has started
/// and its request is complete, whichever comes last, this handler issues one
/// read itself. A FIN then arrives as `.inputClosed` and an RST as a read
/// error; both close the channel.
///
/// Only that one read bypasses the pipeline handler. Bytes it returns are a
/// pipelined request, which the pipeline handler buffers exactly as before; its
/// later reads are swallowed again, so further sends meet TCP backpressure.
final class StreamingPeerClosureHandler: ChannelOutboundHandler, Sendable {
    typealias OutboundIn = NIOAny

    func triggerUserOutboundEvent(context: ChannelHandlerContext, event: Any, promise: EventLoopPromise<Void>?) {
        guard event is StreamingResponseStarted else {
            context.triggerUserOutboundEvent(event, promise: promise)
            return
        }
        context.read()
        promise?.succeed(())
    }
}
#endif
