#if Server
import Foundation

// MARK: - events/subscribe callback verification
extension MCPServer {

    /// JSON-RPC `-32015` CallbackEndpointError with `data.reason`.
    internal static func callbackEndpointError(_ failure: MCPCallbackVerificationFailure) -> JSONRPCError {
        JSONRPCError(
            code: -32015,
            message: "CallbackEndpointError",
            data: .object(["reason": .string(failure.rawValue)])
        )
    }

    /// Verifies the callback of `subscription` and stores it, holding the
    /// subscription key's lock throughout, so overlapping subscribes for one key
    /// cannot challenge with an id other than the one stored.
    ///
    /// The challenge carries the id the subscription will have: the existing
    /// record's on a refresh, otherwise its own, and that record is the one
    /// refreshed, even if it lapsed during verification. Its lifetime is granted from
    /// when verification finished, so a slow handshake cannot eat into it.
    internal func storeVerifiedSubscription(
        _ subscription: MCPEventSubscription,
        provider: any MCPEventProviding,
        now: Date
    ) async throws -> Result<MCPEventUpsertResult, MCPCallbackVerificationFailure> {
        let locks = provider.subscriptionKeyLocks
        let key = subscription.key
        await locks.lock(key)
        do {
            let store = provider.eventSubscriptionStore
            let existing = try await store.subscriptions(principal: subscription.principal, now: now)
                .first { $0.key == key }
            let started = Date()
            if let failure = await verifyCallback(
                of: subscription, challengeId: existing?.id ?? subscription.id, provider: provider, now: now
            ) {
                await locks.unlock(key)
                return .failure(failure)
            }
            let granted = now.addingTimeInterval(max(0, Date().timeIntervalSince(started)))
            // Merge at `now`, the time of the lookup: a record found alive there and
            // challenged with its id is refreshed even if it lapsed during verification.
            let result = try await store.upsert(subscription.granted(at: granted, from: now), now: now)
            await locks.unlock(key)
            return .success(result)
        } catch {
            await locks.unlock(key)
            throw error
        }
    }

    /// Proves the caller controls the callback of `subscription`, unless the
    /// (principal, URL) pair was verified recently.
    private func verifyCallback(
        of subscription: MCPEventSubscription,
        challengeId: String,
        provider: any MCPEventProviding,
        now: Date
    ) async -> MCPCallbackVerificationFailure? {
        let configuration = provider.eventDeliveryConfiguration
        let cache = provider.callbackVerificationCache
        let principal = subscription.principal
        let url = subscription.url
        if await cache.isVerified(principal: principal, url: url, now: now, ttl: configuration.verificationCacheTTL) {
            return nil
        }
        if let failure = await MCPEventDeliveryEngine.verifyCallback(
            url: url, secret: subscription.secret, subscriptionId: challengeId, configuration: configuration
        ) {
            return failure
        }
        await cache.recordSuccess(
            principal: principal, url: url, now: now,
            ttl: configuration.verificationCacheTTL, maxEntries: configuration.verificationCacheMaxEntries
        )
        return nil
    }
}

private extension MCPEventSubscription {
    /// This request moved from `requested` to `granted`: creation, refresh and
    /// expiry shift by the same amount, so the requested lifetime is kept.
    func granted(at granted: Date, from requested: Date) -> MCPEventSubscription {
        let delay = granted.timeIntervalSince(requested)
        return MCPEventSubscription(
            id: id, principal: principal, name: name, arguments: arguments, url: url, secret: secret,
            createdAt: createdAt.addingTimeInterval(delay),
            refreshedAt: refreshedAt.addingTimeInterval(delay),
            expiresAt: expiresAt?.addingTimeInterval(delay),
            cursor: cursor,
            isDeliveryActive: isDeliveryActive,
            consecutiveDeliveryFailures: consecutiveDeliveryFailures,
            lastDeliveryAt: lastDeliveryAt,
            lastDeliveryError: lastDeliveryError,
            failedSince: failedSince
        )
    }
}
#endif
