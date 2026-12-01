#if Client
import SwiftCross

extension MCPServerProxy {
    /// Legacy streamable HTTP replays subscriptions only after its general GET
    /// is ready. Other transports already have their notification stream open.
    internal var defersSubscriptionReplayUntilGeneralSSE: Bool {
        guard case .sse(let sseConfig) = config else { return false }
        return isStreamableMCPURL(sseConfig.url)
    }

    /// Waits for the first general GET attempt, bounded like the classic SSE
    /// endpoint wait. Its result is cached so a fast response cannot be missed.
    internal func waitForGeneralSSE(generation: Int) async throws {
        try Task.checkCancellation()
        guard generation == streamGeneration, !isDisconnecting else { throw CancellationError() }
        if let generalSSEResult {
            return try generalSSEResult.get()
        }
        // A second waiter must not orphan the first one's continuation or
        // register a cancellation handler that could cancel the first wait.
        guard generalSSEContinuation == nil else { throw CancellationError() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                generalSSEContinuation = continuation
                Task { [weak self] in
                    do { try await Task.sleep(nanoseconds: 10_000_000_000) } catch { return }
                    await self?.completeGeneralSSEReadiness(
                        .failure(MCPServerProxyError.communicationError("Timeout waiting for general SSE stream")),
                        generation: generation
                    )
                }
            }
        } onCancel: {
            Task {
                await self.completeGeneralSSEReadiness(.failure(CancellationError()), generation: generation)
            }
        }
        // Cancellation may race a successful GET response before the actor can
        // process the cancellation handler's completion.
        try Task.checkCancellation()
    }

    internal func completeGeneralSSEReadiness(_ result: Result<Void, Error>, generation: Int) {
        guard generation == streamGeneration, generalSSEResult == nil else { return }
        generalSSEResult = result
        let continuation = generalSSEContinuation
        generalSSEContinuation = nil
        continuation?.resume(with: result)
    }
}
#endif
