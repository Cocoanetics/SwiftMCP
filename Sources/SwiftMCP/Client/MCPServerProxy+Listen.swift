#if Client
import Foundation

/// Modern-era server pushes: one `subscriptions/listen` request replaces the
/// legacy general SSE stream and `resources/subscribe`. Its filter follows the
/// registered list-changed handlers and ``subscribedResourceURIs``; any change
/// re-opens it with the new filter.
extension MCPServerProxy {
    internal enum ListenAcknowledgement: Sendable {
        case acknowledged(SubscriptionFilter)
        case superseded
    }

    /// The most a broken HTTP listen stream waits before re-opening.
    private static let maxListenRetryDelay: UInt64 = 30_000_000_000

    /// The `notifications` filter of the listen request, or `nil` when there is
    /// nothing to listen for.
    internal func listenFilter() -> JSONValue? {
        var filter: JSONDictionary = [:]
        if notificationHandlers[NotificationMethod.toolsListChanged] != nil {
            filter["toolsListChanged"] = .bool(true)
        }
        if notificationHandlers[NotificationMethod.resourcesListChanged] != nil {
            filter["resourcesListChanged"] = .bool(true)
        }
        if notificationHandlers[NotificationMethod.promptsListChanged] != nil {
            filter["promptsListChanged"] = .bool(true)
        }
        if !subscribedResourceURIs.isEmpty {
            filter["resourceSubscriptions"] = .array(
                subscribedResourceURIs.map(\.absoluteString).sorted().map { .string($0) }
            )
        }
        return filter.isEmpty ? nil : .object(filter)
    }

    /// (Re-)opens the listen subscription for the current filter on a modern
    /// connection; a no-op on legacy ones. Over HTTP the previous stream is
    /// closed; on a line transport the server ends the previous request when the
    /// new one supersedes it.
    internal func refreshListenSubscription() {
        let hadListen = listenTask != nil
        if case .sse = config {
            listenTask?.cancel()
        }
        listenTask = nil
        guard negotiatedEra == .modern, !isDisconnecting else {
            return
        }
        // Wake waiters even if the old task never began. Its cancellation is
        // only a filter change; callers must wait for the successor instead.
        completeListenAcknowledgement(generation: listenGeneration, result: .success(.superseded))
        listenGeneration += 1
        let generation = listenGeneration
        let filter: JSONValue
        if let current = listenFilter() {
            filter = current
        } else {
            // HTTP tears down its old subscription by cancelling the SSE stream.
            // A line transport has no stream to close, so supersede its stored
            // filter with an acknowledged, one-shot empty listen.
            filter = .object([:])
            if case .sse = config {
                if let empty = SubscriptionFilter(filter) {
                    completeListenAcknowledgement(generation: generation, result: .success(.acknowledged(empty)))
                }
                return
            }
            guard hadListen else { return }
        }
        listenTask = Task { [weak self] in
            await self?.runListen(filter: filter, generation: generation)
        }
    }

    internal func cancelListenSubscription() {
        listenTask?.cancel()
        listenTask = nil
        listenGeneration += 1
        listenCancellationGeneration = listenGeneration
        if let awaiting = lineListenAwaitingAcknowledgement {
            releaseLineListenTurn(heldBy: awaiting)
        }
        failListenAcknowledgements(
            upTo: listenGeneration,
            with: CancellationError()
        )
    }

    /// Waits until the server acknowledged the current listen subscription (its
    /// filter is in effect), the attempt ended, or a timeout passed — so a
    /// modern `subscribeResource` returns only once updates can arrive.
    internal func awaitListenAcknowledgement() async throws -> SubscriptionFilter {
        let initialGeneration = listenGeneration
        while true {
            try Task.checkCancellation()
            guard initialGeneration > listenCancellationGeneration else {
                throw CancellationError()
            }
            let generation = listenGeneration
            let acknowledgement: ListenAcknowledgement
            do {
                acknowledgement = try await listenAcknowledgement(for: generation)
            } catch {
                throw Self.communicationFailure(error)
            }
            try Task.checkCancellation()
            guard initialGeneration > listenCancellationGeneration else {
                throw CancellationError()
            }
            // A filter can be superseded after its acknowledgement resumed us
            // but before this actor task runs again.
            if case .acknowledged(let filter) = acknowledgement, generation == listenGeneration {
                return filter
            }
        }
    }

    private func listenAcknowledgement(for generation: Int) async throws -> ListenAcknowledgement {
        if let result = listenAcknowledgementResults[generation] {
            return try result.get()
        }
        guard generation == listenGeneration else { return .superseded }
        guard listenTask != nil else {
            throw MCPServerProxyError.communicationError("subscriptions/listen was not started")
        }
        let timeout = listenAcknowledgementTimeout
        if listenAcknowledgementTimers[generation] == nil {
            listenAcknowledgementTimers[generation] = Task { [weak self] in
                do { try await Task.sleep(nanoseconds: timeout) } catch { return }
                await self?.listenAcknowledgementTimedOut(generation)
            }
        }
        return try await withCheckedThrowingContinuation { continuation in
            listenAcknowledgementWaiters[generation, default: []].append(continuation)
        }
    }

    private func listenAcknowledgementTimedOut(_ generation: Int) {
        guard !Task.isCancelled else { return }
        completeListenAcknowledgement(
            generation: generation,
            result: .failure(MCPServerProxyError.communicationError(
                "Timed out waiting for subscriptions/listen acknowledgement"
            ))
        )
    }

    private func removeListenWaiters(_ generation: Int) -> [CheckedContinuation<ListenAcknowledgement, Error>] {
        let waiters = listenAcknowledgementWaiters.removeValue(forKey: generation) ?? []
        listenAcknowledgementTimers.removeValue(forKey: generation)?.cancel()
        return waiters
    }

    /// Records a `notifications/subscriptions/acknowledged` for one of our listen requests.
    internal func listenAcknowledged(_ notification: JSONRPCMessage.JSONRPCNotificationData) {
        let rawID = notification.params?["_meta"]?[MCPMetaKey.subscriptionId]
        let id: JSONRPCID? = rawID?.intValue.map { .integer($0) } ?? rawID?.stringValue.map { .string($0) }
        let generation: Int
        if let id, let byID = listenRequestGenerations[id] {
            generation = byID
        } else if let awaiting = lineListenAwaitingAcknowledgement {
            generation = awaiting
            releaseLineListenTurn(heldBy: awaiting)
        } else {
            return
        }
        guard let honored = SubscriptionFilter(notification.params?["notifications"]) else {
            completeListenAcknowledgement(
                generation: generation,
                result: .failure(MCPServerProxyError.communicationError("Invalid subscriptions/listen acknowledgement"))
            )
            return
        }
        completeListenAcknowledgement(generation: generation, result: .success(.acknowledged(honored)))
    }

    private func completeListenAcknowledgement(
        generation: Int,
        result: Result<ListenAcknowledgement, Error>
    ) {
        guard generation == listenGeneration, listenAcknowledgementResults[generation] == nil else { return }
        listenAcknowledgementResults = [generation: result]
        let waiters = removeListenWaiters(generation)
        if !waiters.isEmpty {
            for continuation in waiters {
                switch result {
                case .success(let filter):
                    continuation.resume(returning: filter)
                case .failure(let error):
                    continuation.resume(throwing: error)
                }
            }
            return
        }
    }

    private func failListenAcknowledgements(upTo generation: Int, with error: Error) {
        for waiting in listenAcknowledgementWaiters.keys where waiting <= generation {
            for continuation in removeListenWaiters(waiting) {
                continuation.resume(throwing: error)
            }
        }
        listenAcknowledgementResults = listenAcknowledgementResults.filter { $0.key > generation }
    }

    private func isCurrentListen(_ generation: Int) -> Bool {
        !Task.isCancelled && generation == listenGeneration && negotiatedEra == .modern && !isDisconnecting
    }

    /// Holds one listen request open. A line transport's request ends only when
    /// it is superseded or the connection closes; an HTTP stream that drops is
    /// re-opened with backoff while the subscription is still current.
    private func runListen(filter: JSONValue, generation: Int) async {
        var retryDelay: UInt64 = 1_000_000_000
        while isCurrentListen(generation) {
            switch await runListenAttempt(filter: filter, generation: generation) {
            case .stop:
                return
            case .retry(let resetDelay):
                if resetDelay {
                    retryDelay = 1_000_000_000
                }
            }
            try? await Task.sleep(nanoseconds: retryDelay)
            retryDelay = min(retryDelay * 2, Self.maxListenRetryDelay)
        }
    }

    private enum ListenAttemptResult {
        case stop
        case retry(resetDelay: Bool)
    }

    private func runListenAttempt(filter: JSONValue, generation: Int) async -> ListenAttemptResult {
        if case .sse = config {} else {
            // A line server may apply two listens in either order, and the one
            // applied last wins. Send only after the previous one was answered;
            // a generation superseded meanwhile is never sent.
            await awaitLineListenTurn()
            guard isCurrentListen(generation) else { return .stop }
        }
        let requestID = nextRequestID()
        let request = JSONRPCMessage.request(
            id: requestID,
            method: "subscriptions/listen",
            params: .object(["notifications": filter])
        )
        recordListenRequest(requestID, generation: generation)
        defer { finishListenRequest(requestID, generation: generation) }
        do {
            let response = try await send(request)
            if case .errorResponse(let error) = response {
                logger.warning("[MCP] subscriptions/listen rejected: \(error.error.message)")
                completeListenAcknowledgement(
                    generation: generation,
                    result: .failure(typedModernError(error.error)
                        ?? MCPServerProxyError.communicationError(error.error.message))
                )
                return .stop
            }
            guard case .sse = config else { return .stop }
            return .retry(resetDelay: true)
        } catch {
            completeListenAcknowledgement(
                generation: generation,
                result: .failure(Self.communicationFailure(error))
            )
            guard case .sse = config, isCurrentListen(generation) else { return .stop }
            if case MCPServerProxyError.httpStatus(let status, _) = error, [404, 405].contains(status) {
                logger.warning("[MCP] Server does not support subscriptions/listen (HTTP \(status))")
                return .stop
            }
            logger.info("[MCP] subscriptions/listen stream ended: \(error.localizedDescription); re-opening")
            return .retry(resetDelay: false)
        }
    }

    private func recordListenRequest(_ requestID: JSONRPCID, generation: Int) {
        if case .sse = config {
            listenRequestGenerations[requestID] = generation
        } else {
            lineListenAwaitingAcknowledgement = generation
            // A server that never acknowledges must not hold back every later
            // filter: after the timeout the next listen supersedes this one.
            let timeout = listenAcknowledgementTimeout
            lineListenTurnTimer?.cancel()
            lineListenTurnTimer = Task { [weak self] in
                do { try await Task.sleep(nanoseconds: timeout) } catch { return }
                await self?.lineListenTurnTimedOut(generation)
            }
        }
    }

    private func finishListenRequest(_ requestID: JSONRPCID, generation: Int) {
        listenRequestGenerations[requestID] = nil
        releaseLineListenTurn(heldBy: generation)
        completeListenAcknowledgement(
            generation: generation,
            result: .failure(MCPServerProxyError.communicationError(
                "subscriptions/listen ended before acknowledgement"
            ))
        )
    }

    /// Suspends while a line listen is still waiting for its acknowledgement.
    private func awaitLineListenTurn() async {
        while lineListenAwaitingAcknowledgement != nil {
            await withCheckedContinuation { continuation in
                lineListenTurnWaiters.append(continuation)
            }
        }
    }

    private func lineListenTurnTimedOut(_ generation: Int) {
        guard !Task.isCancelled else { return }
        releaseLineListenTurn(heldBy: generation)
    }

    /// Lets the next line listen go out once `generation` was acknowledged,
    /// answered, or cancelled.
    private func releaseLineListenTurn(heldBy generation: Int) {
        guard lineListenAwaitingAcknowledgement == generation else { return }
        lineListenTurnTimer?.cancel()
        lineListenTurnTimer = nil
        lineListenAwaitingAcknowledgement = nil
        let waiters = lineListenTurnWaiters
        lineListenTurnWaiters = []
        for continuation in waiters {
            continuation.resume()
        }
    }
}
#endif
