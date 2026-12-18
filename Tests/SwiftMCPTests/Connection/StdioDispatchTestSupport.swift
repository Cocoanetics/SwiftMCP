import Testing
import Foundation
@testable import SwiftMCP

#if Server
/// Polls `condition` until it holds or `timeout` passes; records an issue on timeout.
func waitUntil(
    _ description: String,
    timeout: TimeInterval = 10,
    sourceLocation: SourceLocation = #_sourceLocation,
    _ condition: @Sendable () -> Bool
) async {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        guard Date() < deadline else {
            Issue.record("Timed out waiting for \(description)", sourceLocation: sourceLocation)
            return
        }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
}

/// Splits a pipe's bytes into newline-terminated lines, as stdin framing does.
final class PipeLineReader: @unchecked Sendable {
    private let handle: FileHandle
    private var buffer = Data()

    init(_ handle: FileHandle) {
        self.handle = handle
    }

    /// The next line without its newline, or `nil` at end-of-file. Called only
    /// from the transport's serial read queue.
    func nextLine() -> String? {
        while true {
            if let newline = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                let line = buffer[buffer.startIndex..<newline]
                buffer.removeSubrange(buffer.startIndex...newline)
                return String(bytes: line, encoding: .utf8) ?? ""
            }
            let chunk = handle.availableData
            if chunk.isEmpty {
                guard !buffer.isEmpty else { return nil }
                defer { buffer.removeAll() }
                return String(bytes: buffer, encoding: .utf8) ?? ""
            }
            buffer.append(chunk)
        }
    }
}

/// Collects every line the transport writes to its output pipe.
final class OutputCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    private var finished = false

    init(_ handle: FileHandle) {
        let reader = PipeLineReader(handle)
        Thread.detachNewThread { [self] in
            while let line = reader.nextLine() {
                lock.withLock { lines.append(line) }
            }
            lock.withLock { finished = true }
        }
    }

    var allLines: [String] { lock.withLock { lines } }
    var isFinished: Bool { lock.withLock { finished } }

    /// The id of every reply written so far, in write order. Every line must be
    /// one whole JSON-RPC message.
    var replyIDs: [JSONRPCID] {
        allLines.compactMap { line in
            guard let message = try? JSONDecoder().decode(JSONRPCMessage.self, from: Data(line.utf8)) else {
                Issue.record("stdout line is not one whole JSON-RPC message: \(line)")
                return nil
            }
            switch message {
            case .response(let response): return response.id
            case .errorResponse(let response): return response.id
            default: return nil
            }
        }
    }

    func replies(to id: JSONRPCID) -> Int {
        replyIDs.filter { $0 == id }.count
    }

    /// The methods of the server→client requests written so far.
    var outboundRequestMethods: [String] {
        allLines.compactMap { line in
            guard case .request(let request)? = try? JSONDecoder().decode(
                JSONRPCMessage.self, from: Data(line.utf8)
            ) else { return nil }
            return request.method
        }
    }
}

/// Holds `slow` requests until the test releases them or they are cancelled.
final class RequestBarrier: @unchecked Sendable {
    enum Outcome { case released, cancelled }

    private let lock = NSLock()
    private var waiting: [JSONRPCID: CheckedContinuation<Outcome, Never>] = [:]
    private var resolved: [JSONRPCID: Outcome] = [:]

    /// Ids currently held at the barrier.
    var held: Set<JSONRPCID> { lock.withLock { Set(waiting.keys) } }

    func wait(_ id: JSONRPCID) async -> Outcome {
        await withCheckedContinuation { continuation in
            let early: Outcome? = lock.withLock {
                if let outcome = resolved[id] { return outcome }
                waiting[id] = continuation
                return nil
            }
            if let early {
                continuation.resume(returning: early)
            }
        }
    }

    func release(_ id: JSONRPCID) { resolve(id, .released) }
    func cancel(_ id: JSONRPCID) { resolve(id, .cancelled) }

    private func resolve(_ id: JSONRPCID, _ outcome: Outcome) {
        let continuation: CheckedContinuation<Outcome, Never>? = lock.withLock {
            guard resolved[id] == nil else { return nil }
            resolved[id] = outcome
            return waiting.removeValue(forKey: id)
        }
        continuation?.resume(returning: outcome)
    }
}

/// A dispatcher standing in for a server: `initialize` and `fast` answer at
/// once, `slow` waits at the barrier, and `notifications/cancelled` cancels
/// through the session exactly as the real server does.
final class BarrierDispatcher: MCPDispatcher, @unchecked Sendable {
    let barrier = RequestBarrier()
    private let lock = NSLock()
    private var log: [String] = []

    /// "enter <method> <id>" / "exit <method> <id>" in dispatch order.
    var events: [String] { lock.withLock { log } }

    func index(of event: String) -> Int? { events.firstIndex(of: event) }

    private func record(_ event: String) {
        lock.withLock { log.append(event) }
    }

    func handle(_ batch: [JSONRPCMessage]) async -> [JSONRPCMessage] {
        var replies: [JSONRPCMessage] = []
        for message in batch {
            if let reply = await handle(message) {
                replies.append(reply)
            }
        }
        return replies
    }

    func handle(_ message: JSONRPCMessage) async -> JSONRPCMessage? {
        switch message {
        case .request(let request):
            return await handleRequest(request)
        case .notification(let notification):
            record("notify \(notification.method)")
            if notification.method == "notifications/cancelled",
               case .string(let id)? = notification.params?["requestId"] {
                await Session.current?.cancelInFlightRequest(id: .string(id))
            }
            return nil
        default:
            return nil
        }
    }

    private func handleRequest(_ request: JSONRPCMessage.JSONRPCRequestData) async -> JSONRPCMessage? {
        let tag = "\(request.method) \(Self.describe(request.id))"
        record("enter \(tag)")
        defer { record("exit \(tag)") }
        if request.method == "ask" {
            return await askClient(request.id, tag: tag)
        }
        guard request.method == "slow" else {
            return .response(.init(id: request.id, result: .object([:])))
        }
        let session = Session.current
        let barrier = barrier
        let id = request.id
        await session?.registerInFlightRequest(id: id) { barrier.cancel(id) }
        let outcome = await withTaskCancellationHandler {
            await barrier.wait(id)
        } onCancel: {
            barrier.cancel(id)
        }
        let wasCancelled = await session?.unregisterInFlightRequest(id: id) ?? false
        record("\(outcome) \(tag)")
        // Like the real server: a request cancelled through its session has its
        // reply suppressed; a bare task cancellation becomes an error reply.
        if wasCancelled {
            return nil
        }
        guard outcome == .released else {
            return .errorResponse(.init(id: id, error: .init(code: -32603, message: "Request cancelled")))
        }
        return .response(.init(id: id, result: .object([:])))
    }

    /// Makes a server→client `roots/list` round-trip, as a tool asking for
    /// sampling or elicitation does, and replies once the client answered.
    private func askClient(_ id: JSONRPCID, tag: String) async -> JSONRPCMessage? {
        do {
            _ = try await Session.current?.request(method: "roots/list")
            record("answered \(tag)")
            return .response(.init(id: id, result: .object([:])))
        } catch {
            record("failed \(tag)")
            return nil
        }
    }

    static func describe(_ id: JSONRPCID) -> String {
        switch id {
        case .string(let value): return value
        case .integer(let value): return String(value)
        }
    }
}

/// A decoupled stdio transport over real pipes, driven by the barrier dispatcher.
final class StdioHarness: @unchecked Sendable {
    let dispatcher = BarrierDispatcher()
    let transport: StdioTransport
    let output: OutputCollector
    private let input = Pipe()
    private let outputPipe = Pipe()
    private let lock = NSLock()
    private var runTask: Task<Void, Never>?
    private var returned = false

    init(policy: StdioDispatchPolicy, cancellationGrace: TimeInterval = 5) {
        let reader = PipeLineReader(input.fileHandleForReading)
        transport = StdioTransport(
            dispatchPolicy: policy,
            input: { reader.nextLine() },
            output: outputPipe.fileHandleForWriting
        )
        transport.cancellationGrace = cancellationGrace
        transport.connect(to: dispatcher)
        output = OutputCollector(outputPipe.fileHandleForReading)
    }

    var hasReturned: Bool { lock.withLock { returned } }

    /// Cancels the task running `run()`.
    func cancelRun() {
        lock.withLock { runTask }?.cancel()
    }

    func start() {
        let transport = transport
        let task = Task { [self] in
            try? await transport.run()
            lock.withLock { returned = true }
        }
        lock.withLock { runTask = task }
    }

    /// Writes every line in one `write`, as a client piping a script would.
    func send(_ lines: String...) {
        let payload = lines.map { $0 + "\n" }.joined()
        input.fileHandleForWriting.write(Data(payload.utf8))
    }

    /// Writes the legacy handshake in one write.
    func sendHandshake() {
        send(Self.request(id: 1, method: "initialize"), Self.initialized)
    }

    func closeInput() {
        try? input.fileHandleForWriting.close()
    }

    /// Closes stdin, waits for `run()` to return, then ends the output pipe.
    func finish() async {
        closeInput()
        await waitUntil("run() to return") { self.hasReturned }
        try? outputPipe.fileHandleForWriting.close()
        await waitUntil("stdout to close") { self.output.isFinished }
    }

    static let initialized = #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#

    static func request(id: Int, method: String) -> String {
        #"{"jsonrpc":"2.0","id":\#(id),"method":"\#(method)"}"#
    }

    static func request(id: String, method: String) -> String {
        #"{"jsonrpc":"2.0","id":"\#(id)","method":"\#(method)"}"#
    }

    /// A modern (`2026-07-28`) request: no handshake, its revision in `_meta`.
    static func modernRequest(id: String, method: String) -> String {
        #"{"jsonrpc":"2.0","id":"\#(id)","method":"\#(method)","#
            + #""params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}"#
    }

    static func cancel(_ id: String) -> String {
        #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"\#(id)"}}"#
    }
}
#endif
