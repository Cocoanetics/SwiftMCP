#if Server
import Foundation
import HTTPTypes
import Logging
import NIOConcurrencyHelpers
import NIOCore
import NIOHTTP1

/// A channel handler that logs both incoming and outgoing HTTP messages: each request, each
/// response and each part of an SSE stream at `trace`, the start of an SSE stream at `info`.
///
/// The level is asked for again with every part of a message, so that one raised at run time
/// takes effect on the connections that are already open. While `trace` is off, a body passes
/// without being read.
///
/// It's unchecked Sendable because we use NIOLock for sequential access to request/response state
final class HTTPLogger: ChannelDuplexHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias InboundOut = HTTPServerRequestPart
    typealias OutboundIn = HTTPServerResponsePart
    typealias OutboundOut = HTTPServerResponsePart

    /// The part of a body that passed while `trace` was on, and the size of the rest.
    internal struct LoggedBody {
        var text = ""
        var unreadBytes = 0
    }

    internal lazy var httpLogger = Logger(label: "com.cocoanetics.SwiftMCP.HTTP")
    internal lazy var sseLogger = Logger(label: "com.cocoanetics.SwiftMCP.SSE")
    internal let lock = NIOLock()

    // Track current request/response state
    internal var currentRequestHead: HTTPRequestHead?
    internal var currentRequestBody = LoggedBody()
    internal var currentResponseHead: HTTPResponseHead?
    internal var currentResponseBody = LoggedBody()
    internal var isSSEConnection = false

    private let copyText: (ByteBuffer) -> String

    /// - Parameter copyText: Copies a part of a body for the log. A test can count the copies here.
    init(copyText: @escaping (ByteBuffer) -> String = { String(buffer: $0) }) {
        self.copyText = copyText
    }

    /// Log incoming requests and forward them to the next handler
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let reqPart = unwrapInboundIn(data)

        lock.withLock {
            switch reqPart {
            case .head(let head):
                // Check if this is an SSE connection
                if head.uri.hasPrefix("/sse") || (head.uri.hasPrefix("/mcp") && head.method == .GET) {
                    isSSEConnection = true
                }

                // Log previous request if exists
                logCurrentRequest()

                currentRequestHead = head
                currentRequestBody = LoggedBody()

            case .body(let buffer):
                append(buffer, to: &currentRequestBody)

            case .end:
                logCurrentRequest()
                currentRequestHead = nil
                currentRequestBody = LoggedBody()
            }
        }

        context.fireChannelRead(data)
    }

    /// Log outgoing responses and forward them to the next handler
    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        let resPart = unwrapOutboundIn(data)

        lock.withLock {
            switch resPart {
            case .head(let head):
                // For SSE connections, only log the initial response headers
                if isSSEConnection {
                    sseLogger.info("Connection Established:\n\(text(head))")
                } else {
                    // Log previous response if exists
                    logCurrentResponse()
                    currentResponseHead = head
                    currentResponseBody = LoggedBody()
                }

            case .body(let body):
                if case .byteBuffer(let buffer) = body {
                    if isSSEConnection {
                        // For SSE, log each message immediately
                        sseLogger.trace("SSE: \(copyText(buffer))")
                    } else {
                        append(buffer, to: &currentResponseBody)
                    }
                }

            case .end:
                if !isSSEConnection {
                    logCurrentResponse()
                    currentResponseHead = nil
                    currentResponseBody = LoggedBody()
                }
            }
        }

        context.write(data, promise: promise)
    }

    func flush(context: ChannelHandlerContext) {
        context.flush()
    }

    /// Adds a part of a body to what the log will show of it. The part is only read if the
    /// message would be logged now.
    private func append(_ part: ByteBuffer, to body: inout LoggedBody) {
        if httpLogger.logLevel <= .trace {
            body.text += copyText(part)
        } else {
            body.unreadBytes += part.readableBytes
        }
    }

    internal func logCurrentRequest() {
        guard let head = currentRequestHead else { return }
        httpLogger.trace("\(head.method) \(head.uri) \(head.version)\n\(text(head.headers))\(text(currentRequestBody))")
    }

    internal func logCurrentResponse() {
        guard let head = currentResponseHead else { return }
        httpLogger.trace("\(text(head))\(text(currentResponseBody))")
    }

    private func text(_ head: HTTPResponseHead) -> String {
        "\(head.version) \(head.status.code) \(head.status.reasonPhrase)\n\(text(head.headers))"
    }

    /// The header lines and the empty line after them. Of a header that authenticates a
    /// client or names its session, the log shows only that it was there.
    private func text(_ headers: HTTPHeaders) -> String {
        var lines = ""
        for (name, value) in headers {
            let isCredential = HTTPField.Name(name).map(HTTPField.Name.credentials.contains) ?? false
            lines += "\(name): \(isCredential ? "<redacted>" : value)\n"
        }
        return lines + "\n"
    }

    private func text(_ body: LoggedBody) -> String {
        let gap = body.unreadBytes > 0 ? "[\(body.unreadBytes) bytes passed while trace was off]\n" : ""
        return gap + (body.text.isEmpty ? "" : body.text + "\n")
    }

    func handlerAdded(context: ChannelHandlerContext) {
        lock.withLock {
            currentRequestHead = nil
            currentRequestBody = LoggedBody()
            currentResponseHead = nil
            currentResponseBody = LoggedBody()
            isSSEConnection = false
        }
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        lock.withLock {
            // Log any pending messages
            logCurrentRequest()
            if !isSSEConnection {
                logCurrentResponse()
            }

            // Clear state
            currentRequestHead = nil
            currentRequestBody = LoggedBody()
            currentResponseHead = nil
            currentResponseBody = LoggedBody()
            isSSEConnection = false
        }
    }
}
#endif
