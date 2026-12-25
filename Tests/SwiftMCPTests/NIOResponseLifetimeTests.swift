#if Server
import Foundation
import HTTPTypes
import Logging
import NIOCore
import NIOEmbedded
import NIOHTTPTypes
import Testing
@testable import SwiftMCP

@Suite("NIO response task lifetime", .serialized)
struct NIOResponseLifetimeTests {
    private let logger = Logger(label: "NIOResponseLifetimeTests")

    private func channel(in registry: NIOConnectionRegistry) async throws -> NIOAsyncTestingChannel {
        let channel = await NIOAsyncTestingChannel(handlers: [])
        try await channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 80)).get()
        #expect(registry.register(channel))
        return channel
    }

    @Test("Closing a channel cancels only its tasks and refuses later dispatch")
    func cancellationIsScopedToChannel() async throws {
        let registry = NIOConnectionRegistry(logger: logger)
        let first = try await channel(in: registry)
        let second = try await channel(in: registry)
        let firstCancelled = HTTPTransportBox(false)
        let secondCancelled = HTTPTransportBox(false)
        let firstFinished = HTTPTransportBox(false)
        let secondFinished = HTTPTransportBox(false)
        let lateStarted = HTTPTransportBox(false)
        let firstStream = AsyncStream<Void>.makeStream()
        let secondStream = AsyncStream<Void>.makeStream()
        registry.spawn(on: first) {
            await withTaskCancellationHandler {
                for await _ in firstStream.stream {}
            } onCancel: {
                firstCancelled.value = true
            }
            firstFinished.value = true
        }
        registry.spawn(on: second) {
            await withTaskCancellationHandler {
                for await _ in secondStream.stream {}
            } onCancel: {
                secondCancelled.value = true
            }
            secondFinished.value = true
        }

        try await first.close().get()
        let ended = await HTTPTransportTestHelpers.waitForCondition(timeoutNanoseconds: 5_000_000_000) {
            firstFinished.value
        }
        #expect(ended)
        #expect(firstCancelled.value)
        #expect(!secondCancelled.value)
        #expect(!secondFinished.value)
        #expect(second.isActive)

        registry.spawn(on: first) { lateStarted.value = true }
        await registry.quiesce(slowHandlerWarningAfter: 5)
        #expect(secondCancelled.value)
        #expect(secondFinished.value)
        #expect(!lateStarted.value)
        #expect(!second.isActive)
        _ = try await first.finish(acceptAlreadyClosed: true)
        _ = try await second.finish(acceptAlreadyClosed: true)
    }

    @Test("Shutdown still joins a disconnected task that is finishing cancellation")
    func disconnectedTaskRemainsTrackedUntilFinished() async throws {
        let registry = NIOConnectionRegistry(logger: logger)
        let first = try await channel(in: registry)
        let second = try await channel(in: registry)
        let release = HTTPTransportBox<CheckedContinuation<Void, Never>?>(nil)
        let cancelled = HTTPTransportBox(false)
        let finished = HTTPTransportBox(false)
        let quiesced = HTTPTransportBox(false)
        registry.spawn(on: first) {
            await withTaskCancellationHandler {
                await withCheckedContinuation { release.value = $0 }
            } onCancel: {
                cancelled.value = true
            }
            finished.value = true
        }
        let started = await HTTPTransportTestHelpers.waitForCondition { release.value != nil }
        #expect(started)
        try await first.close().get()
        let sawCancellation = await HTTPTransportTestHelpers.waitForCondition(timeoutNanoseconds: 5_000_000_000) {
            cancelled.value
        }
        #expect(sawCancellation)
        #expect(registry.taskCount == 1, "A disconnected task remains tracked until its cleanup finishes")
        let stop = Task {
            await registry.quiesce(slowHandlerWarningAfter: 5)
            quiesced.value = true
        }
        // The second channel's close proves quiesce has started. The first
        // channel is gone, but its still-running task must remain joinable.
        try await second.closeFuture.get()
        #expect(!finished.value)
        #expect(!quiesced.value)
        release.value?.resume()
        release.value = nil
        await stop.value
        #expect(finished.value)
        #expect(quiesced.value)
        #expect(registry.taskCount == 0)
        _ = try await first.finish(acceptAlreadyClosed: true)
        _ = try await second.finish(acceptAlreadyClosed: true)
    }

    @Test("A blocked response write limits demand, and cancels its stream on close or shutdown",
          arguments: [false, true], [false, true])
    func backpressuredResponseDrains(serverShutdown: Bool, observed: Bool) async throws {
        let registry = NIOConnectionRegistry(logger: logger)
        let pulls = HTTPTransportBox(0)
        let cancellations = HTTPTransportBox(0)
        let stream = AsyncStream<Data>(unfolding: {
            pulls.modify { $0 += 1 }
            return Data(repeating: 1, count: 64 << 10)
        }, onCancel: { cancellations.modify { $0 += 1 } })
        let engine = HTTPSSETransport(server: Calculator())
        if observed { engine.exchangeObserver = SilentObserver() }
        engine.addRoute(.get, "/blocked", handler: { _ in .eventStream(stream) })
        let writes = HeldBodyWrites()
        let handler = NIOHTTPChannelHandler(engine: engine, logger: logger, connections: registry)
        let channel = await NIOAsyncTestingChannel(handlers: [writes, handler])
        try await channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 80)).get()
        #expect(registry.register(channel))
        let head = HTTPRequest(method: .get, scheme: "http", authority: "localhost", path: "/blocked")
        try await channel.writeInbound(HTTPRequestPart.head(head))
        try await channel.writeInbound(HTTPRequestPart.end(nil))
        let blocked = await HTTPTransportTestHelpers.waitForCondition { writes.heldCount.value == 1 }
        #expect(blocked)
        #expect(pulls.value == 1, "The consumer must await the first write before pulling another chunk")

        if !serverShutdown { try await channel.close().get() }
        await registry.quiesce(slowHandlerWarningAfter: 5)
        #expect(!channel.isActive)
        #expect(writes.heldCount.value == 1)
        #expect(pulls.value == 1, "Closing a blocked writer must not consume the rest of the response")
        #expect(registry.taskCount == 0)
        // An observer passes the cancellation on in a task of its own.
        let told = await HTTPTransportTestHelpers.waitForCondition(timeoutNanoseconds: 5_000_000_000) {
            cancellations.value > 0
        }
        #expect(told, "The stream must learn that its client left during a write")
        #expect(cancellations.value == 1)
        _ = try await channel.finish(acceptAlreadyClosed: true)
    }

    @Test("A response whose client left before it was ready has its stream cancelled")
    func discardedResponseIsCancelled() async throws {
        let registry = NIOConnectionRegistry(logger: logger)
        let pulls = HTTPTransportBox(0)
        let cancellations = HTTPTransportBox(0)
        let started = HTTPTransportBox(false)
        let engine = HTTPSSETransport(server: Calculator())
        engine.addRoute(.get, "/late", handler: { _ in
            started.value = true
            // Ends when the closed channel cancels this handler.
            for await _ in AsyncStream<Never>(unfolding: {
                try? await Task.sleep(nanoseconds: 60_000_000_000)
                return nil
            }) {}
            return .eventStream(AsyncStream(unfolding: {
                pulls.modify { $0 += 1 }
                return nil
            }, onCancel: { cancellations.modify { $0 += 1 } }))
        })
        let handler = NIOHTTPChannelHandler(engine: engine, logger: logger, connections: registry)
        let channel = await NIOAsyncTestingChannel(handler: handler)
        try await channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 80)).get()
        #expect(registry.register(channel))
        let head = HTTPRequest(method: .get, scheme: "http", authority: "localhost", path: "/late")
        try await channel.writeInbound(HTTPRequestPart.head(head))
        try await channel.writeInbound(HTTPRequestPart.end(nil))
        #expect(await HTTPTransportTestHelpers.waitForCondition { started.value })
        try await channel.close().get()
        await registry.quiesce(slowHandlerWarningAfter: 5)
        #expect(cancellations.value == 1)
        #expect(pulls.value == 0)
        _ = try await channel.finish(acceptAlreadyClosed: true)
    }

    @Test("A quiet response consumer finishes on close without server shutdown")
    func quietResponseTaskFinishes() async throws {
        let registry = NIOConnectionRegistry(logger: logger)
        let terminated = HTTPTransportBox(false)
        let (stream, continuation) = AsyncStream<Data>.makeStream()
        continuation.onTermination = { _ in terminated.value = true }
        continuation.yield(Data("data: open\n\n".utf8))
        let engine = HTTPSSETransport(server: Calculator())
        engine.addRoute(.get, "/quiet", handler: { _ in .eventStream(stream) })
        let handler = NIOHTTPChannelHandler(engine: engine, logger: logger, connections: registry)
        let channel = await NIOAsyncTestingChannel(handler: handler)
        try await channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 80)).get()
        #expect(registry.register(channel))
        let head = HTTPRequest(method: .get, scheme: "http", authority: "localhost", path: "/quiet")
        try await channel.writeInbound(HTTPRequestPart.head(head))
        try await channel.writeInbound(HTTPRequestPart.end(nil))
        _ = try await channel.waitForOutboundWrite(as: HTTPResponsePart.self)
        _ = try await channel.waitForOutboundWrite(as: HTTPResponsePart.self)
        #expect(registry.taskCount == 1)
        try await channel.close().get()
        let drained = await HTTPTransportTestHelpers.waitForCondition(timeoutNanoseconds: 5_000_000_000) {
            terminated.value && registry.taskCount == 0
        }
        #expect(drained, "The producer and its response task must finish before whole-server quiesce")
        await registry.quiesce(slowHandlerWarningAfter: 5)
        _ = try await channel.finish(acceptAlreadyClosed: true)
    }
}

/// Has every response pass through a recorder.
private struct SilentObserver: HTTPExchangeObserver {
    func bodyCaptureLimit(for request: HTTPRequest) -> Int? { 0 }
    func exchangeEnded(_ exchange: HTTPExchange) {}
}

/// A socket whose first body write cannot complete until it closes. Holding
/// the promise makes backpressure deterministic without filling a TCP buffer.
private final class HeldBodyWrites: ChannelDuplexHandler, @unchecked Sendable {
    typealias InboundIn = HTTPRequestPart
    typealias OutboundIn = HTTPResponsePart
    let heldCount = HTTPTransportBox(0)
    private var pending: [EventLoopPromise<Void>] = []

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        if case .body = unwrapOutboundIn(data) {
            heldCount.modify { $0 += 1 }
            if let promise { pending.append(promise) }
        } else {
            context.write(data, promise: promise)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        for promise in pending { promise.fail(ChannelError.ioOnClosedChannel) }
        pending.removeAll()
        context.fireChannelInactive()
    }
}
#endif
