#if Server
import Foundation
import HTTPTypes
import Logging
import NIOConcurrencyHelpers
import NIOCore
import NIOHTTP1

/// A channel handler that logs both incoming and outgoing HTTP messages: each request, each
/// response and each part of an SSE stream at `trace`, the start of a stream that a client
/// opened with a `GET` at `info`.
///
/// The level is asked for again with every part of a message, so that one raised at run time
/// takes effect on the connections that are already open. While `trace` is off, a body passes
/// without being read. If a part of it did, only its size is logged, and so it is of a body
/// that is longer than ``LoggedBody/limit``.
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
        /// How many bytes of a body are kept in memory until it is complete.
        static let limit = 1 << 20

        private(set) var size = 0
        /// Decoded only when all are there, because a character can be split between two.
        /// `nil` once a part has passed while `trace` was off, or the body is over the limit.
        /// Then the log shows only the size: what is left could begin in the middle of an
        /// access token.
        private(set) var parts: [ByteBuffer]? = []

        mutating func append(_ part: ByteBuffer, isLogged: Bool) {
            size += part.readableBytes
            if isLogged, size <= Self.limit { parts?.append(part) } else { parts = nil }
        }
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
    private var requestMethod = HTTPMethod.GET
    /// Whether the current response is a stream of MCP messages.
    private var isEventStream = false

    private let redactedHeaders: () -> Set<HTTPField.Name>
    private let copyText: (ByteBuffer) -> String

    /// - Parameters:
    ///   - redactedHeaders: Headers whose values are left out, besides those that carry
    ///     credentials by their definition or by their name. Asked for with every message, so
    ///     that a name added at run time counts on the connections that are already open.
    ///   - copyText: Copies a body, or an event of a stream, for the log. A test can count
    ///     the copies here.
    init(
        redactedHeaders: @escaping () -> Set<HTTPField.Name> = { [] },
        copyText: @escaping (ByteBuffer) -> String = { String(buffer: $0) }
    ) {
        self.redactedHeaders = redactedHeaders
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
                requestMethod = head.method
                currentRequestHead = head
                currentRequestBody = LoggedBody()

            case .body(let buffer):
                currentRequestBody.append(buffer, isLogged: isTracing)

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
                let hasEvents = head.headers["Content-Type"].contains {
                    $0.lowercased().hasPrefix("text/event-stream")
                }
                // A part of another route's stream could begin in the middle of an access token.
                isEventStream = hasEvents && isMCPEndpoint
                // For SSE connections, only log the initial response headers
                if isEventStream, requestMethod == .GET {
                    sseLogger.info("Connection Established:\n\(text(head))")
                } else if isEventStream {
                    // Not a connection: any request of a client can be answered with a stream.
                    httpLogger.trace("\(text(head))")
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
                        currentResponseBody.append(buffer, isLogged: isTracing)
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

    /// Whether a message would be logged now.
    private var isTracing: Bool { httpLogger.logLevel <= .trace }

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
        let redacted = redactedHeaders().union(HTTPField.Name.credentials)
        var lines = ""
        for (name, value) in headers {
            lines += "\(name): \(text(value, of: name, redacting: redacted))\n"
        }
        return lines + "\n"
    }

    /// Of a header that authenticates a client the log shows only that it was there, of a
    /// session ID the start, and of any other value nothing after a `?` or `#`. The value can be
    /// a URL without looking like one, as `app:/callback?code=…` or `login?state=…` in `Location`.
    private func text(_ value: String, of header: String, redacting redacted: Set<HTTPField.Name>) -> String {
        guard let name = HTTPField.Name(header) else { return .redacted }
        if name == .mcpSessionID, let sessionID = UUID(uuidString: value) { return sessionID.abbreviated }
        return name.soundsSecret || redacted.contains(name) ? .redacted : value.redactedURL
    }

    private func text(_ body: LoggedBody) -> String {
        guard body.size > 0 else { return "" }
        if isIssuerEndpoint { return "[\(body.size) bytes of an OAuth message left out]\n" }
        guard let parts = body.parts else {
            let reason = body.size > LoggedBody.limit
                ? "the log takes up to \(LoggedBody.limit)" : "trace was not on for all of them"
            return "[\(body.size) bytes left out, \(reason)]\n"
        }
        let bytes = parts.reduce(into: ByteBuffer()) { $0.writeImmutableBuffer($1) }
        return copyText(bytes).redactedMessage + "\n"
    }

    /// Whether the current messages belong to an endpoint of the authorization server, be it
    /// forwarded to the issuer or a route that the server's owner added.
    private var isIssuerEndpoint: Bool { isRequest(for: HTTPSSETransport.issuerEndpoints) }

    /// Whether the current messages belong to an endpoint where the library itself writes the
    /// streams, one whole event at a time.
    private var isMCPEndpoint: Bool { isRequest(for: ["/mcp", "/sse"]) }

    private func isRequest(for endpoints: [String]) -> Bool {
        let router = Router()
        let path = router.pathSegments(HTTPSSETransport.parseURI(requestTarget).path)
        return endpoints.contains { router.matchPattern($0, against: path) != nil }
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
