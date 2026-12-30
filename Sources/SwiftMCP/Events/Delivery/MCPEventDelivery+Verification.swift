#if Server
//
//  MCPEventDelivery+Verification.swift
//  SwiftMCP
//
//  Sends the callback verification challenge of `events/subscribe` through the
//  same URL policy, signing and no-redirect transport as deliveries, and
//  remembers successful verifications for a bounded time.
//

import Foundation

/// Why a webhook callback failed verification; reported as `data.reason` of the
/// JSON-RPC `-32015` (CallbackEndpointError) answer to `events/subscribe`.
public enum MCPCallbackVerificationFailure: String, Error, Sendable, Equatable {
    /// The receiver answered, but not 2xx with the echoed challenge (a 3xx redirect included).
    case challengeFailed = "challenge_failed"
    /// The receiver did not answer within the delivery timeout.
    case timeout
    /// The local server could not admit a request; the callback was not contacted.
    case localCapacity = "local_capacity"
    /// The URL was blocked by the policy, did not resolve, or the connection failed.
    case unreachable
}

extension MCPEventDeliveryEngine {
    /// Most response bytes read for a verification echo.
    static let verificationResponseLimit = 4096

    /// POSTs a fresh signed challenge to `url` once, without retries, and
    /// checks the echo. Returns `nil` when the receiver proved control.
    static func verifyCallback(
        url: String,
        secret: String,
        subscriptionId: String,
        configuration: MCPEventDeliveryConfiguration
    ) async -> MCPCallbackVerificationFailure? {
        guard let target = URL(string: url) else { return .unreachable }
        let transport: any MCPWebhookTransport
        do {
            transport = try await configuration.transport.admitted(url: target, timeout: configuration.timeout)
        } catch is MCPWebhookAdmissionError { return .localCapacity } catch { return .unreachable }
        do {
            // The same vetting as every delivery attempt: HTTPS, public addresses only.
            _ = try await configuration.urlPolicy.validate(url, resolver: configuration.resolver)
        } catch {
            return .unreachable
        }
        let challenge = WebhookCallbackVerification.Challenge()
        guard let signer = try? WebhookSigner(secret: secret), let body = try? challenge.body() else {
            return .challengeFailed
        }
        let headers = signedHeaders(
            signer: signer,
            messageId: "msg_verify_" + UUID().uuidString.lowercased(),
            body: body,
            subscriptionId: subscriptionId,
            configuration: configuration
        )
        let response: MCPWebhookResponse
        do {
            response = try await transport.post(
                url: target, headers: headers, body: body,
                timeout: configuration.timeout, maxResponseBytes: verificationResponseLimit
            )
        } catch is MCPWebhookAdmissionError {
            return .localCapacity
        } catch {
            return (error as? URLError)?.code == .timedOut ? .timeout : .unreachable
        }
        let valid = WebhookCallbackVerification.isValidResponse(
            statusCode: response.statusCode, body: response.body ?? Data(), for: challenge
        )
        return valid ? nil : .challengeFailed
    }
}

/// Successful callback verifications per (principal, callback URL), so a
/// subscribe refresh skips the challenge. Bounded by age and entry count; only
/// successes are recorded.
actor MCPCallbackVerificationCache {
    private struct Key: Hashable {
        let principal: String
        let url: String
    }

    private var verifiedAt: [Key: Date] = [:]

    /// Whether `url` was verified for `principal` less than `ttl` ago.
    func isVerified(principal: String, url: String, now: Date, ttl: TimeInterval) -> Bool {
        let key = Key(principal: principal, url: url)
        guard let date = verifiedAt[key] else { return false }
        guard date <= now, now.timeIntervalSince(date) < ttl else {
            verifiedAt.removeValue(forKey: key)
            return false
        }
        return true
    }

    /// Records a successful verification, dropping lapsed entries and then the
    /// oldest ones beyond `maxEntries`.
    func recordSuccess(principal: String, url: String, now: Date, ttl: TimeInterval, maxEntries: Int) {
        guard ttl > 0, maxEntries > 0 else { return }
        verifiedAt = verifiedAt.filter { now.timeIntervalSince($0.value) < ttl }
        verifiedAt[Key(principal: principal, url: url)] = now
        while verifiedAt.count > maxEntries,
              let oldest = verifiedAt.min(by: { $0.value < $1.value })?.key {
            verifiedAt.removeValue(forKey: oldest)
        }
    }
}

/// One holder at a time per subscription key, so a subscribe's existing-record
/// lookup, callback verification and store write are not interleaved with
/// another subscribe for the same key. Waiters are served in arrival order.
actor MCPSubscriptionKeyLock {
    private var held: Set<MCPEventSubscriptionKey> = []
    private var waiters: [MCPEventSubscriptionKey: [CheckedContinuation<Void, Never>]] = [:]

    func lock(_ key: MCPEventSubscriptionKey) async {
        guard held.contains(key) else {
            held.insert(key)
            return
        }
        await withCheckedContinuation { waiters[key, default: []].append($0) }
    }

    /// Hands the key to the next waiter, or releases it.
    func unlock(_ key: MCPEventSubscriptionKey) {
        guard var queue = waiters[key], !queue.isEmpty else {
            held.remove(key)
            return
        }
        let next = queue.removeFirst()
        waiters[key] = queue.isEmpty ? nil : queue
        next.resume()
    }
}
#endif
