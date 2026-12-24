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
/// without being read. If a part of it did, only its size is logged.
///
/// Nobody who reads the log may be able to act as a client. So it shows no credentials in
/// headers, no query of a URL, no access token in a message, only the start of a session ID,
/// and only the size of a body for or from the authorization server.
///
/// It's unchecked Sendable because we use NIOLock for sequential access to request/response state
final class HTTPLogger: ChannelDuplexHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias InboundOut = HTTPServerRequestPart
    typealias OutboundIn = HTTPServerResponsePart
    typealias OutboundOut = HTTPServerResponsePart

    /// A body as it passes by.
    internal struct LoggedBody {
        var size = 0
        /// Decoded only when all are there, because a character can be split between two.
        /// `nil` once a part has passed while `trace` was off. Then the log shows only the
        /// size: what is left could begin in the middle of an access token.
        var parts: [ByteBuffer]? = []
    }

    internal lazy var httpLogger = Logger(label: "com.cocoanetics.SwiftMCP.HTTP")
    internal lazy var sseLogger = Logger(label: "com.cocoanetics.SwiftMCP.SSE")
    internal let lock = NIOLock()

    // Track current request/response state
    internal var currentRequestHead: HTTPRequestHead?
    internal var currentRequestBody = LoggedBody()
    internal var currentResponseHead: HTTPResponseHead?
    internal var currentResponseBody = LoggedBody()

    /// The target of the last request. The pipeline passes on the next request only after the
    /// response to this one, so what is written belongs to it.
    private var requestTarget = ""
    /// Whether the last request asked for a stream of events that stays open.
    private var requestsEventStream = false
    /// Whether the current response is that stream.
    private var isEventStream = false

    private let redactedHeaders: Set<HTTPField.Name>
    private let copyText: (ByteBuffer) -> String

    /// - Parameters:
    ///   - redactedHeaders: Headers whose values are left out, besides those that carry
    ///     credentials by their definition or by their name.
    ///   - copyText: Copies a body, or an event of a stream, for the log. A test can count
    ///     the copies here.
    init(
        redactedHeaders: Set<HTTPField.Name> = [],
        copyText: @escaping (ByteBuffer) -> String = { String(buffer: $0) }
    ) {
        self.redactedHeaders = redactedHeaders.union(HTTPField.Name.credentials)
        self.copyText = copyText
    }

    /// Log incoming requests and forward them to the next handler
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let reqPart = unwrapInboundIn(data)

        lock.withLock {
            switch reqPart {
            case .head(let head):
                // Log previous request if exists
                logCurrentRequest()

                requestTarget = head.uri
                requestsEventStream = head.uri.hasPrefix("/sse")
                    || (head.uri.hasPrefix("/mcp") && head.method == .GET)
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
                isEventStream = requestsEventStream && head.headers["Content-Type"].contains {
                    $0.lowercased().hasPrefix("text/event-stream")
                }
                // For SSE connections, only log the initial response headers
                if isEventStream {
                    sseLogger.info("Connection Established:\n\(text(head))")
                } else {
                    // Log previous response if exists
                    logCurrentResponse()
                    currentResponseHead = head
                    currentResponseBody = LoggedBody()
                }

            case .body(let body):
                if case .byteBuffer(let buffer) = body {
                    if isEventStream {
                        // For SSE, log each message immediately
                        sseLogger.trace("SSE: \(copyText(buffer).redactedMessage)")
                    } else {
                        append(buffer, to: &currentResponseBody)
                    }
                }

            case .end:
                if !isEventStream {
                    logCurrentResponse()
                    currentResponseHead = nil
                    currentResponseBody = LoggedBody()
                }
                isEventStream = false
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
        body.size += part.readableBytes
        if httpLogger.logLevel <= .trace {
            body.parts?.append(part)
        } else {
            body.parts = nil
        }
    }

    internal func logCurrentRequest() {
        guard let head = currentRequestHead else { return }
        httpLogger.trace("""
            \(head.method) \(head.uri.redactedURL) \(head.version)
            \(text(head.headers))\(text(currentRequestBody))
            """)
    }

    internal func logCurrentResponse() {
        guard let head = currentResponseHead else { return }
        httpLogger.trace("\(text(head))\(text(currentResponseBody))")
    }

    private func text(_ head: HTTPResponseHead) -> String {
        "\(head.version) \(head.status.code) \(head.status.reasonPhrase)\n\(text(head.headers))"
    }

    /// The header lines and the empty line after them.
    private func text(_ headers: HTTPHeaders) -> String {
        var lines = ""
        for (name, value) in headers {
            lines += "\(name): \(text(value, of: name))\n"
        }
        return lines + "\n"
    }

    /// Of a header that authenticates a client the log shows only that it was there, of a
    /// session ID the start, and of a URL, as in `Location` or `Referer`, no query.
    private func text(_ value: String, of header: String) -> String {
        guard let name = HTTPField.Name(header) else { return value }
        if name == .mcpSessionID, let sessionID = UUID(uuidString: value) { return sessionID.abbreviated }
        if name.soundsSecret || redactedHeaders.contains(name) { return .redacted }
        return value.hasPrefix("/") || value.contains("://") ? value.redactedURL : value
    }

    private func text(_ body: LoggedBody) -> String {
        guard body.size > 0 else { return "" }
        if isIssuerEndpoint { return "[\(body.size) bytes of an OAuth message left out]\n" }
        guard let parts = body.parts else {
            return "[\(body.size) bytes left out, trace was not on for all of them]\n"
        }
        let bytes = parts.reduce(into: ByteBuffer()) { $0.writeImmutableBuffer($1) }
        return copyText(bytes).redactedMessage + "\n"
    }

    /// Whether the current messages belong to an endpoint of the authorization server, be it
    /// forwarded to the issuer or a route that the server's owner added.
    private var isIssuerEndpoint: Bool {
        let router = Router()
        let path = router.pathSegments(HTTPSSETransport.parseURI(requestTarget).path)
        return HTTPSSETransport.issuerEndpoints.contains { router.matchPattern($0, against: path) != nil }
    }

    func handlerAdded(context: ChannelHandlerContext) {
        lock.withLock {
            currentRequestHead = nil
            currentRequestBody = LoggedBody()
            currentResponseHead = nil
            currentResponseBody = LoggedBody()
            isEventStream = false
        }
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        lock.withLock {
            // Log any pending messages
            logCurrentRequest()
            if !isEventStream {
                logCurrentResponse()
            }

            // Clear state
            currentRequestHead = nil
            currentRequestBody = LoggedBody()
            currentResponseHead = nil
            currentResponseBody = LoggedBody()
            isEventStream = false
        }
    }
}
#endif
