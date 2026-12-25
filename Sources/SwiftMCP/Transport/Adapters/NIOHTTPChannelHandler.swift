//
//  NIOHTTPChannelHandler.swift
//  SwiftMCP
//
//  The per-connection channel handler of `NIOHTTPServerAdapter.swift`: HTTP/1
//  request parts in, an `EngineResponse` written back — buffered, or drained
//  chunk-by-chunk for SSE. Part of the server code linking swift-nio.
//

#if Server
import Foundation
import Logging
@preconcurrency import NIOCore
import NIOFoundationCompat
import NIOHTTP1
import NIOHTTPTypes
import NIOHTTPTypesHTTP1
import HTTPTypes

/// The per-connection NIO channel handler: parses HTTP/1 request parts into an
/// `HTTPRequest` + an `AsyncStream<Data>` body, hands them to ``MCPHTTPEngine``,
/// and writes the ``EngineResponse`` back — buffered, or drained chunk-by-chunk
/// for SSE (one flush per event).
final class NIOHTTPChannelHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPRequestPart
    typealias OutboundOut = HTTPResponsePart

    private var requestState: RequestState = .idle
    /// Increments per request head; lets the post-response check recognize
    /// whether a `.streaming` state still belongs to *its* request or to a
    /// pipelined successor.
    private var requestGeneration = 0
    /// The generation whose streaming response started while its request body
    /// was still arriving; its request end arms the peer-closure read.
    private var earlyStreamGeneration: Int?
    private let engine: any MCPHTTPEngine
    private let logger: Logger
    private let connections: NIOConnectionRegistry

    init(engine: any MCPHTTPEngine, logger: Logger, connections: NIOConnectionRegistry) {
        self.engine = engine
        self.logger = logger
        self.connections = connections
    }

    func channelInactive(context: ChannelHandlerContext) {
        abortInFlightRequestBody()
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        abortInFlightRequestBody()
        context.close(promise: nil)
    }

    /// Ends a mid-request body stream when the connection dies. Without this,
    /// a handler consuming an upload would wait for the next chunk forever —
    /// leaking the handler task and everything it holds open.
    private func abortInFlightRequestBody() {
        if case .streaming(_, let body, _) = requestState {
            body.abort()
        }
        requestState = .idle
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let channelEvent = event as? ChannelEvent, channelEvent == .inputClosed {
            context.close(promise: nil)
            return
        }
        context.fireUserInboundEventTriggered(event)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let requestPart = unwrapInboundIn(data)

        switch (requestPart, requestState) {

        // HEAD — create stream and dispatch handler immediately
        case (.head(let head), _):
            let sizeLimit = engine.maxBodySize(for: head)
            if let contentLength = head.headerFields[.contentLength],
               let length = Int(contentLength), length > sizeLimit {
                logger.warning("Rejecting request with Content-Length \(length) > max \(sizeLimit)")
                rejectOversizedRequest(context: context, limit: sizeLimit)
                requestState = .rejected
                return
            }

            // Watermarked handoff: pausing reads when the consumer lags lets
            // TCP flow control push back on the sender, instead of a fast
            // upload with a slow downstream (e.g. Drive) queueing the entire
            // body in memory.
            let channel = context.channel
            let body = InboundBodyBuffer(
                pauseReads: {
                    channel.setOption(ChannelOptions.autoRead, value: false).whenComplete { _ in }
                },
                resumeReads: {
                    channel.setOption(ChannelOptions.autoRead, value: true).whenComplete { _ in
                        channel.read()
                    }
                }
            )
            requestState = .streaming(head: head, body: body, bytesWritten: 0)
            requestGeneration &+= 1
            dispatchRoute(context: context, head: head, body: body)

        // BODY — append chunk to the buffer
        case (.body(let buffer), .streaming(let head, let body, let bytesWritten)):
            let sizeLimit = engine.maxBodySize(for: head)
            let newTotal = bytesWritten + buffer.readableBytes
            guard newTotal <= sizeLimit else {
                logger.warning("Rejecting request: body size \(newTotal) > max \(sizeLimit)")
                body.abort()
                rejectOversizedRequest(context: context, limit: sizeLimit)
                requestState = .rejected
                return
            }
            if let bytes = buffer.getBytes(at: buffer.readerIndex, length: buffer.readableBytes) {
                body.append(Data(bytes))
            }
            requestState = .streaming(head: head, body: body, bytesWritten: newTotal)

        // END — finish the stream
        case (.end, .streaming(_, let body, _)):
            finishRequest(context: context, body: body)

        // Rejection / unexpected states
        case (.body, .rejected), (.end, .rejected):
            if case .end = requestPart { requestState = .idle }
        case (.body, _):
            logger.warning("Received unexpected body without a valid head")
        case (.end, .idle):
            logger.warning("Received end without prior request state")
        }
    }

    private func finishRequest(context: ChannelHandlerContext, body: InboundBodyBuffer) {
        defer { requestState = .idle }
        body.finish()
        if earlyStreamGeneration == requestGeneration {
            earlyStreamGeneration = nil
            context.triggerUserOutboundEvent(StreamingResponseStarted(), promise: nil)
        }
    }

    func channelReadComplete(context: ChannelHandlerContext) {
        context.flush()
    }

    // MARK: - Dispatch

    private func dispatchRoute(context: ChannelHandlerContext, head: HTTPRequest, body: InboundBodyBuffer) {
        let channel = context.channel
        let engine = self.engine
        let generation = requestGeneration
        let peerAddress = channel.remoteAddress?.peerAddress
        // Cancelled when this channel closes, including while a quiet response
        // waits for its next chunk. Shutdown still joins the task's cleanup.
        connections.spawn(on: channel) {
            let response = await engine.handle(head: head, bodyStream: body.stream, peerAddress: peerAddress)
            // An aborted body means the channel-read layer owns the
            // connection: it already answered (413 oversize) or the peer is
            // gone. Writing a second response for the same request trips
            // NIO's pipeline handler `fatalError` and kills the process. A closed
            // channel (peer gone, adapter shutting down) has nobody to write to.
            guard !body.wasAborted, channel.isActive else {
                // The discarded response may carry an SSE stream the engine
                // already opened (and, for a general stream, promoted to the
                // session's primary). Nothing will ever drain or bind it, so
                // hand it back for reconciliation instead of leaking a
                // routable-looking stream that black-holes routed sends.
                response.ended(written: false)
                await Self.reconcileDiscardedResponse(response, engine: engine)
                return
            }
            await self.writeEngineResponse(response, to: channel, engine: engine, generation: generation)
            // A handler that responded without consuming its body to the end
            // leaves the connection unresynchronizable (and, with reads
            // paused at the watermark, wedged). Close it — but only when the
            // streaming state still belongs to this request, not a pipelined
            // successor. A closed channel has nothing left to resynchronize
            // (`channelInactive` reset the state), and its loop may be going
            // down: the adapter closes every connection before the loops, and
            // a closed channel never turns active again, so this check holds.
            guard channel.isActive else { return }
            channel.eventLoop.execute {
                if case .streaming = self.requestState, self.requestGeneration == generation {
                    self.abortInFlightRequestBody()
                    channel.close(promise: nil)
                }
            }
        }
    }

    /// Reconcile the engine's SSE state for a response that is being discarded
    /// unwritten. Registering the (already dead) connection makes the engine's
    /// liveness guard reject it and start the stream's retention clock, so the
    /// stream — and any primary-general claim it holds — expires normally
    /// instead of surviving as an undrained, never-expiring black hole. Any
    /// stream is cancelled, so that a route's own one can free what it holds.
    private static func reconcileDiscardedResponse(
        _ response: EngineResponse,
        engine: any MCPHTTPEngine
    ) async {
        guard case .sse(let stream, let registration) = response.body else { return }
        if let registration,
           let token = await engine.registerConnection(DeadSSEConnection(), for: registration) {
            await engine.connectionDisconnected(token)
        }
        await stream.cancel()
    }

    private func writeEngineResponse(
        _ response: EngineResponse,
        to channel: Channel,
        engine: any MCPHTTPEngine,
        generation: Int
    ) async {
        switch response.body {
        case .buffered(let data):
            let fields = HTTPResponseDefaults.buffered(response.headerFields, bodyLength: data?.count)
            let head = HTTPResponse(status: response.status, headerFields: fields)
            channel.write(HTTPResponsePart.head(head), promise: nil)
            if let data, !data.isEmpty {
                channel.write(HTTPResponsePart.body(channel.allocator.buffer(data: data)), promise: nil)
            }
            channel.writeAndFlush(HTTPResponsePart.end(nil)).whenComplete { result in
                response.ended(written: (try? result.get()) != nil)
            }

        case .sse(let stream, let registration):
            // SSE: write the head immediately so the client can start consuming,
            // bind the live connection, then drain — flushing per event.
            let fields = HTTPResponseDefaults.streaming(response.headerFields)
            let head = HTTPResponse(status: response.status, headerFields: fields)
            channel.writeAndFlush(HTTPResponsePart.head(head), promise: nil)
            // Let the peer's FIN or RST close the channel while the stream is quiet.
            channel.eventLoop.execute { self.watchForPeerClosure(of: generation, on: channel) }

            let connection = NIOSSEConnection(channel: channel, connections: connections)
            if let registration,
               let token = await engine.registerConnection(connection, for: registration) {
                channel.closeFuture.whenComplete { _ in
                    Task { await engine.connectionDisconnected(token) }
                }
            }

            for await chunk in stream {
                // Cancelled while it waited for this chunk, so the stream knows.
                guard !Task.isCancelled else { return }
                // From here on it does not wait, and has to be told.
                guard channel.isActive else {
                    await stream.cancel()
                    return
                }
                // Await each write. Fire-and-forget writes let a fast producer
                // queue an entire large body in the channel's outbound buffer
                // while a slow client drains it — memory grows by the full
                // response size — and writes to a closed channel fail silently,
                // so the loop would keep pulling the rest of the stream into a
                // dead connection. A failed write stops the pull, which is what
                // carries backpressure (and client aborts) to the producer.
                let buffer = channel.allocator.buffer(data: chunk)
                do {
                    try await channel.writeAndFlush(HTTPResponsePart.body(buffer)).get()
                } catch {
                    // A failed write means this response can no longer reach
                    // the client — but not necessarily that the socket died
                    // (a pipeline or encoder state error fails the write and
                    // leaves the connection open). Close it so the client
                    // reconnects and `closeFuture` reconciles the engine's
                    // stream state; returning without closing leaves an
                    // ESTABLISHED connection whose stream nobody drains, and
                    // every later send "succeeds" into that void. Gated on
                    // liveness: a write that failed because the channel (or
                    // its event loop) is already going down needs no close.
                    if channel.isActive {
                        channel.close(promise: nil)
                    }
                    await stream.cancel()
                    return
                }
            }

            guard !Task.isCancelled else { return }
            connection.endResponse()
        }
    }

    /// Arms ``StreamingPeerClosureHandler``'s read for a started stream once its
    /// request is complete. Until then reads still pass the pipeline handler,
    /// paced by the body's own backpressure, so the request end arms it instead.
    private func watchForPeerClosure(of generation: Int, on channel: Channel) {
        guard channel.isActive, generation == requestGeneration else { return }
        if case .streaming = requestState {
            earlyStreamGeneration = generation
        } else {
            channel.triggerUserOutboundEvent(StreamingResponseStarted(), promise: nil)
        }
    }

    // MARK: - Oversize rejection

    private func rejectOversizedRequest(context: ChannelHandlerContext, limit: Int) {
        let reply = HTTPResponseDefaults.oversizedBody(limit: limit)
        let head = HTTPResponse(status: reply.status, headerFields: reply.headerFields)
        let body = context.channel.allocator.buffer(data: reply.body)
        context.channel.write(HTTPResponsePart.head(head), promise: nil)
        context.channel.write(HTTPResponsePart.body(body), promise: nil)
        context.channel.writeAndFlush(HTTPResponsePart.end(nil), promise: nil)
        context.close(promise: nil)
    }
}
#endif
