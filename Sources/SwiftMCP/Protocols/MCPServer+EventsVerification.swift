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

    /// Proves the caller controls the callback of `subscription` before it is
    /// stored, unless the (principal, URL) pair was verified recently. The
    /// challenge carries the id the subscription will have: the existing
    /// record's on a refresh, otherwise its own.
    internal func verifyCallback(
        of subscription: MCPEventSubscription,
        provider: any MCPEventProviding,
        now: Date
    ) async throws -> MCPCallbackVerificationFailure? {
        let configuration = provider.eventDeliveryConfiguration
        let cache = provider.callbackVerificationCache
        let principal = subscription.principal
        let url = subscription.url
        if await cache.isVerified(principal: principal, url: url, now: now, ttl: configuration.verificationCacheTTL) {
            return nil
        }
        let existing = try await provider.eventSubscriptionStore.subscriptions(principal: principal, now: now)
            .first { $0.key == subscription.key }
        if let failure = await MCPEventDeliveryEngine.verifyCallback(
            url: url, secret: subscription.secret,
            subscriptionId: existing?.id ?? subscription.id, configuration: configuration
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
#endif
