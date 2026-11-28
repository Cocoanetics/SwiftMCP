#if Client
import Foundation

/// The `events/poll` loop of one subscription, as returned by
/// ``MCPServerProxy/pollEventsLoop(name:arguments:cursor:maxAgeMs:maxEvents:minimumIntervalMs:sleep:)``.
///
/// Each iterator polls only from inside `next()`: there is no background task,
/// so a consumer that stops iterating stops the polling, and cancelling the
/// consuming task ends iteration.
public struct MCPEventPollSequence: AsyncSequence, Sendable {
    public typealias Element = EventsPollResult

    let proxy: MCPServerProxy
    let params: EventsPollParams
    let minimumIntervalMs: Int
    let sleep: @Sendable (_ milliseconds: Int) async throws -> Void

    public func makeAsyncIterator() -> Iterator {
        Iterator(sequence: self, cursor: params.cursor)
    }

    public struct Iterator: AsyncIteratorProtocol {
        let sequence: MCPEventPollSequence
        var cursor: String?
        /// Milliseconds to wait before the next poll; `nil` polls at once.
        var pendingDelay: Int?
        var finished = false

        init(sequence: MCPEventPollSequence, cursor: String?) {
            self.sequence = sequence
            self.cursor = cursor
        }

        public mutating func next() async throws -> EventsPollResult? {
            guard !finished else {
                return nil
            }
            do {
                if let pendingDelay {
                    try await sequence.sleep(pendingDelay)
                    self.pendingDelay = nil
                }
                try Task.checkCancellation()
                let params = sequence.params
                let result = try await sequence.proxy.pollEvents(
                    name: params.name,
                    arguments: params.arguments,
                    cursor: cursor,
                    maxAgeMs: params.maxAgeMs,
                    maxEvents: params.maxEvents
                )
                cursor = result.cursor
                if result.hasMore != true {
                    pendingDelay = Swift.max(result.nextPollMs ?? 1000, sequence.minimumIntervalMs)
                }
                return result
            } catch {
                finished = true
                if error is CancellationError || Task.isCancelled {
                    return nil
                }
                throw error
            }
        }
    }
}
#endif
