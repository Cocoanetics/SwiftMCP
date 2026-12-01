#if Client
import SwiftCross

extension MCPServerProxy {
    /// Waits for the first general GET attempt, bounded like the classic SSE
    /// endpoint wait. Its result is cached so a fast response cannot be missed.
    internal func waitForGeneralSSE(generation: Int) async throws {
        try Task.checkCancellation()
        guard generation == streamGeneration, !isDisconnecting else { throw CancellationError() }
        if let generalSSEResult {
            return try generalSSEResult.get()
        }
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
