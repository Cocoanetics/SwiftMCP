#if Client && !os(Windows)
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(Android)
import Android
#endif

/// A newline-delimited connection to a Unix-domain socket, on plain POSIX sockets
/// so the client needs no swift-nio. Wrapped in ``LineConnectionTransport`` for
/// ``MCPServerProxy``.
///
/// One reader thread blocks in `read(2)` and frames lines as they arrive, in
/// order; writes block under a lock. `stop()` shuts the socket down, which wakes
/// both, and the descriptor is closed only once neither can touch it again — a
/// closed descriptor number can be reused at once by an unrelated file.
final class UnixSocketClientConnection: StdioConnection, @unchecked Sendable {
    private let path: String

    /// Held around every write, and around closing the descriptor.
    private let writeLock = NSLock()
    /// Guards the descriptor state below.
    private let stateLock = NSLock()
    private var descriptor: Int32 = -1
    private var isStopped = false
    private var readerRunning = false

    init(path: String) {
        self.path = path
    }

    func start() async throws {
        let path = self.path
        // A connect can block on Linux while a busy listener's backlog is full.
        let connected = try await Task.detached { try UnixSocket.connect(path: path) }.value
        let accepted: Bool = stateLock.withLock {
            guard descriptor < 0, !isStopped else { return false }
            descriptor = connected
            return true
        }
        if !accepted {
            _ = close(connected)
        }
    }

    func lines() async -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let claimed: Int32? = stateLock.withLock {
                guard descriptor >= 0, !isStopped, !readerRunning else { return nil }
                readerRunning = true
                return descriptor
            }
            guard let claimed else {
                continuation.finish(throwing: MCPServerProxyError.communicationError("Unix socket not connected"))
                return
            }
            Thread.detachNewThread { [self] in
                readLines(from: claimed, into: continuation)
            }
        }
    }

    func write(_ data: Data) async throws {
        try writeLock.withLock {
            let target: Int32? = stateLock.withLock { isStopped || descriptor < 0 ? nil : descriptor }
            guard let target else {
                throw MCPServerProxyError.communicationError("Unix socket not connected")
            }
            try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                guard var pointer = raw.baseAddress else { return }
                var remaining = raw.count
                while remaining > 0 {
                    let written = Self.systemSend(target, pointer, remaining)
                    if written < 0 && errno == EINTR { continue }
                    guard written > 0 else {
                        throw UnixSocketError.operationFailed(operation: "write()", path: path, errno: errno)
                    }
                    pointer = pointer.advanced(by: written)
                    remaining -= written
                }
            }
        }
    }

    func stop() async {
        let wasOpen: Bool = stateLock.withLock {
            defer { isStopped = true }
            guard !isStopped, descriptor >= 0 else { return false }
            // Wakes a blocked read (EOF) and a blocked write (EPIPE). Done under the
            // lock so the reader's `closeIfIdle()` cannot close the descriptor — and
            // free its number for reuse — before this shuts it down.
            _ = shutdown(descriptor, Int32(SHUT_RDWR))
            return true
        }
        guard wasOpen else { return }
        closeIfIdle()
    }

    /// Closes the descriptor once stopped, no write is in progress and the reader
    /// has returned. Called by `stop()` and by the reader as it exits.
    private func closeIfIdle() {
        writeLock.withLock {
            stateLock.withLock {
                guard isStopped, !readerRunning, descriptor >= 0 else { return }
                _ = close(descriptor)
                descriptor = -1
            }
        }
    }

    private func readLines(from source: Int32, into continuation: AsyncThrowingStream<String, Error>.Continuation) {
        let framer = LineFramer()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var failure: Error?
        while true {
            let count = buffer.withUnsafeMutableBytes { read(source, $0.baseAddress, $0.count) }
            if count > 0 {
                framer.append(Data(buffer[0..<count]))
                for line in framer.extractLines() {
                    continuation.yield(line)
                }
                continue
            }
            if count < 0 && errno == EINTR { continue }
            if count < 0, !stateLock.withLock({ isStopped }) {
                failure = UnixSocketError.operationFailed(operation: "read()", path: path, errno: errno)
            }
            break
        }
        if failure == nil, let remainder = framer.remainder() {
            continuation.yield(remainder)
        }
        continuation.finish(throwing: failure)
        stateLock.withLock { readerRunning = false }
        closeIfIdle()
    }

    /// Writes without raising `SIGPIPE`: Apple platforms set `SO_NOSIGPIPE` on the
    /// socket; elsewhere `send(2)` takes `MSG_NOSIGNAL`.
    private static func systemSend(_ descriptor: Int32, _ pointer: UnsafeRawPointer, _ count: Int) -> Int {
        #if canImport(Darwin)
        return Darwin.write(descriptor, pointer, count)
        #else
        return send(descriptor, pointer, count, Int32(MSG_NOSIGNAL))
        #endif
    }
}
#endif
