#if Client
import Foundation

/// One element of an `events/stream` subscription, as yielded by
/// ``MCPServerProxy/streamEvents(name:arguments:cursor:maxAgeMs:heartbeatMs:reconnect:)``.
public enum EventStreamElement: Sendable, Equatable {
    /// `notifications/events/active`: the stream is confirmed, or a gap was
    /// detected (`truncated`) and `cursor` is a fresh position. `heartbeatMs` is
    /// the interval the server granted.
    case active(cursor: String?, truncated: Bool, heartbeatMs: Int?)

    /// `notifications/events/event`: one occurrence.
    case event(MCPEventOccurrence)

    /// `notifications/events/heartbeat`: the position checked up to.
    case heartbeat(cursor: String?)

    /// `notifications/events/error`: a recoverable failure; the stream stays open.
    case error(JSONRPCError)

    /// `notifications/events/terminated`: the subscription has ended; the
    /// sequence finishes after this element without reconnecting.
    case terminated(reason: JSONRPCError)
}

/// How an `events/stream` sequence detects a dead stream and re-opens it.
///
/// A stream with no message for ``heartbeatTimeoutFactor`` × the granted
/// `heartbeatMs` is abandoned and re-opened from the last cursor. Failed
/// attempts back off exponentially from ``initialDelayMs`` up to
/// ``maximumDelayMs``, plus ``jitter``. The waits are injectable so tests stay
/// deterministic.
public struct MCPEventStreamReconnect: Sendable {
    /// How many granted heartbeat intervals may pass without a message.
    public static let heartbeatTimeoutFactor = 3

    /// Longest heartbeat interval the watchdog honours (one hour), however large
    /// a server's grant; keeps the timeout from overflowing.
    public static let maximumHeartbeatMs = 3_600_000

    /// Whether a dropped or silent stream is re-opened; when `false` the
    /// sequence throws instead.
    public var isEnabled: Bool

    /// Backoff before the first reconnect attempt.
    public var initialDelayMs: Int

    /// Longest backoff between reconnect attempts.
    public var maximumDelayMs: Int

    /// Waits out a reconnect backoff of the given milliseconds.
    public var sleep: @Sendable (_ milliseconds: Int) async throws -> Void

    /// Waits out one liveness window of the given milliseconds; the watchdog
    /// cancels it whenever a message arrives.
    public var watchdogSleep: @Sendable (_ milliseconds: Int) async throws -> Void

    /// Extra milliseconds added to a backoff of the given length.
    public var jitter: @Sendable (_ delayMs: Int) -> Int

    public init(
        isEnabled: Bool = true,
        initialDelayMs: Int = 1000,
        maximumDelayMs: Int = 30_000,
        sleep: @escaping @Sendable (_ milliseconds: Int) async throws -> Void = Self.sleep(milliseconds:),
        watchdogSleep: @escaping @Sendable (_ milliseconds: Int) async throws -> Void = Self.sleep(milliseconds:),
        jitter: @escaping @Sendable (_ delayMs: Int) -> Int = { Int.random(in: 0...max($0 / 2, 0)) }
    ) {
        self.isEnabled = isEnabled
        self.initialDelayMs = initialDelayMs
        self.maximumDelayMs = maximumDelayMs
        self.sleep = sleep
        self.watchdogSleep = watchdogSleep
        self.jitter = jitter
    }

    /// Reconnects with the default backoff.
    public static var `default`: Self { Self() }

    /// Never reconnects: a dropped or silent stream throws.
    public static var disabled: Self { Self(isEnabled: false) }

    /// `Task.sleep` for the given milliseconds, clamped to `0...` three hours.
    public static func sleep(milliseconds: Int) async throws {
        let clamped = min(max(milliseconds, 0), heartbeatTimeoutFactor * maximumHeartbeatMs)
        try await Task.sleep(nanoseconds: UInt64(clamped) * 1_000_000)
    }

    /// The silence after which a stream granted `heartbeatMs` counts as dead.
    static func timeout(heartbeatMs: Int) -> Int {
        min(max(heartbeatMs, 1), maximumHeartbeatMs) * heartbeatTimeoutFactor
    }

    /// The backoff before reconnect attempt `attempt` (1-based): doubling from
    /// ``initialDelayMs``, capped at ``maximumDelayMs``, plus ``jitter``.
    func delay(beforeAttempt attempt: Int) -> Int {
        let ceiling = max(maximumDelayMs, 0)
        let base = min(max(initialDelayMs, 0) << min(max(attempt - 1, 0), 20), ceiling)
        return base + max(jitter(base), 0)
    }
}
#endif
