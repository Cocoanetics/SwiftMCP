//
//  MCPEventStreamRegistry.swift
//  SwiftMCP
//
//  Live `events/stream` push streams of one provider. `emit` fans each recorded
//  occurrence out to the matching streams; every stream has its own bounded
//  buffer, so a slow consumer never blocks `emit`.
//

import Foundation

/// Tunables of `events/stream` push delivery.
public struct MCPEventStreamConfiguration: Sendable {
    /// Heartbeat interval granted when the client suggests none, in seconds.
    public var defaultHeartbeat: TimeInterval
    /// Shortest heartbeat interval granted, in seconds.
    public var minHeartbeat: TimeInterval
    /// Longest heartbeat interval granted, in seconds.
    public var maxHeartbeat: TimeInterval
    /// Occurrences buffered per stream before it overflows and resumes from the log.
    public var bufferCapacity: Int
    /// Delay between heartbeats; must propagate `CancellationError` so an ended
    /// stream stops waiting.
    public var sleep: @Sendable (TimeInterval) async throws -> Void

    public init(
        defaultHeartbeat: TimeInterval = 30,
        minHeartbeat: TimeInterval = 5,
        maxHeartbeat: TimeInterval = 300,
        bufferCapacity: Int = 256,
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = {
            try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000))
        }
    ) {
        self.minHeartbeat = max(0.001, minHeartbeat)
        self.maxHeartbeat = max(self.minHeartbeat, maxHeartbeat)
        self.defaultHeartbeat = min(max(defaultHeartbeat, self.minHeartbeat), self.maxHeartbeat)
        self.bufferCapacity = max(1, bufferCapacity)
        self.sleep = sleep
    }

    /// The interval granted for a client suggestion of `requestedMs`, clamped to the server's range.
    func grantedHeartbeat(requestedMs: Int?) -> TimeInterval {
        guard let requestedMs else { return defaultHeartbeat }
        return min(max(TimeInterval(requestedMs) / 1000, minHeartbeat), maxHeartbeat)
    }
}

/// What a live stream receives from its registry, in order.
enum MCPEventStreamItem: Sendable {
    case event(MCPEventLogRecord)
    /// Time for a heartbeat; `cursor` is the latest position fanned out for the
    /// stream's event name, or `nil` when none was since the stream registered.
    case heartbeat(cursor: String?)
}

/// Why the registry ended a stream's buffer.
enum MCPEventStreamEnd: Sendable, Equatable {
    /// The buffer was full; the stream resumes from the log.
    case overflow
    /// The server shut down, the provider closed its streams or the principal was revoked.
    case closed
}

/// What a stream registers for.
struct MCPEventStreamSpec: Sendable {
    /// The `events/stream` request id.
    let id: JSONRPCID
    /// The stream's run, stable across overflow re-registrations.
    let run: UUID
    let principal: String
    let name: String
    let filter: JSONValue
}

/// One stream's registration: its buffer and why the registry ended it.
struct MCPEventStreamSubscription: Sendable {
    let token: UUID
    let items: AsyncStream<MCPEventStreamItem>
    let ending: MCPEventStreamEnding
}

/// Set once by the registry before it finishes a stream's buffer.
final class MCPEventStreamEnding: @unchecked Sendable {
    private let lock = NSLock()
    private var value: MCPEventStreamEnd?

    var reason: MCPEventStreamEnd? {
        lock.withLock { value }
    }

    func set(_ reason: MCPEventStreamEnd) {
        lock.withLock { if value == nil { value = reason } }
    }
}

/// A first-in, first-out lock held across suspensions.
///
/// `emit` holds it from the log append through the fan-out, so concurrent emits
/// reach the streams in cursor order; a stream holds it while it registers and
/// reads its starting position, so no occurrence is both behind that position
/// and still on its way to the stream's buffer.
actor MCPEventPublishLock {
    private var held = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        guard held else {
            held = true
            return
        }
        // Ownership is handed over by `release()`.
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if waiters.isEmpty {
            held = false
        } else {
            waiters.removeFirst().resume()
        }
    }
}

/// Live push streams of one provider.
actor MCPEventStreamRegistry {
    /// Serializes log appends with fan-out and with stream registration.
    nonisolated let publishLock = MCPEventPublishLock()

    private struct Entry {
        /// The `events/stream` request id.
        let id: JSONRPCID
        /// The stream's run (see ``begin(_:)``), stable across overflow re-registrations.
        let run: UUID
        let principal: String
        let name: String
        let filter: JSONValue
        /// Latest cursor fanned out for `name`, matching or not.
        var position: String?
        /// Buffers an item; `false` when the buffer is full.
        let send: @Sendable (MCPEventStreamItem) -> Bool
        /// Ends the buffer with a reason.
        let cancel: @Sendable (MCPEventStreamEnd) -> Void
    }

    private var entries: [UUID: Entry] = [:]
    /// Runs that have not finished yet, with whoever waits for them.
    private var runs: [UUID: [CheckedContinuation<Void, Never>]] = [:]

    /// A stream's run starts; ``close(principal:)`` waits for it to ``finish(_:)``.
    func begin(_ run: UUID) {
        runs[run] = runs[run] ?? []
    }

    /// A stream's run has sent its last message.
    func finish(_ run: UUID) {
        runs.removeValue(forKey: run)?.forEach { $0.resume() }
    }

    /// Registers a stream; occurrences of its event matching its filter are buffered for it from now on.
    func register(_ stream: MCPEventStreamSpec, capacity: Int) -> MCPEventStreamSubscription {
        let token = UUID()
        let ending = MCPEventStreamEnding()
        let (items, continuation) = AsyncStream.makeStream(
            of: MCPEventStreamItem.self,
            bufferingPolicy: .bufferingOldest(max(1, capacity))
        )
        entries[token] = Entry(
            id: stream.id,
            run: stream.run,
            principal: stream.principal,
            name: stream.name,
            filter: stream.filter,
            send: {
                if case .dropped = continuation.yield($0) { return false }
                return true
            },
            cancel: {
                ending.set($0)
                continuation.finish()
            }
        )
        return MCPEventStreamSubscription(token: token, items: items, ending: ending)
    }

    /// Drops a stream that ended on its own (cancelled, failed or finished).
    func unregister(_ token: UUID) {
        entries.removeValue(forKey: token)
    }

    /// Fans `record`, already appended to the log, out to every matching stream.
    /// A stream whose buffer is full is ended with ``MCPEventStreamEnd/overflow``.
    func publish(_ record: MCPEventLogRecord) {
        let name = record.occurrence.name
        for (token, var entry) in entries where entry.name == name {
            entry.position = record.occurrence.cursor ?? entry.position
            entries[token] = entry
            guard MCPEventFilter.matches(entry.filter, attributes: record.attributes) else { continue }
            if !entry.send(.event(record)) {
                entries.removeValue(forKey: token)
                entry.cancel(.overflow)
            }
        }
    }

    /// Queues a heartbeat behind the occurrences already buffered for the stream.
    func heartbeat(_ token: UUID) {
        guard let entry = entries[token] else { return }
        // A full buffer drops the heartbeat; the next `publish` reports the overflow.
        _ = entry.send(.heartbeat(cursor: entry.position))
    }

    /// Ends every stream, or those of `principal`, with ``MCPEventStreamEnd/closed``,
    /// and returns once each has sent `terminated` and its final result.
    func close(principal: String? = nil) async {
        var closing: [UUID] = []
        for (token, entry) in entries where principal == nil || entry.principal == principal {
            entries.removeValue(forKey: token)
            entry.cancel(.closed)
            closing.append(entry.run)
        }
        for run in closing {
            await withCheckedContinuation { continuation in
                if runs[run] != nil {
                    runs[run]?.append(continuation)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    /// The request ids of the live streams.
    var streamIDs: [JSONRPCID] {
        entries.values.map(\.id)
    }
}
