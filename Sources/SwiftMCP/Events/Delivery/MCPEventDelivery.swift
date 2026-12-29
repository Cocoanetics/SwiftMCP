#if Server
//
//  MCPEventDelivery.swift
//  SwiftMCP
//
//  Webhook delivery engine for `events/*`: signs each occurrence with
//  Standard Webhooks, sends it through the SSRF policy without following
//  redirects, retries transient failures with backoff and reports an outcome
//  per subscription. Phase 4 of #204.
//

import Foundation
import SwiftCross
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(Android)
import Android
#elseif canImport(Bionic)
import Bionic
#endif

/// How delivery to one subscription ended.
public enum MCPEventDeliveryStatus: String, Codable, Sendable, Equatable {
    /// The receiver answered 2xx.
    case delivered
    /// The receiver refused the delivery and it was not retried (for example 410, 413 or another 4xx).
    case rejected
    /// The URL was blocked, local admission was unavailable, or all attempts failed transiently.
    case failed
}

/// Result of delivering one occurrence to one subscription.
public struct MCPEventDeliveryOutcome: Codable, Sendable, Equatable {
    public let subscriptionId: String
    public let eventId: String
    public let status: MCPEventDeliveryStatus
    /// Requests actually sent; `0` if the URL was blocked before any attempt.
    public let attempts: Int
    public let statusCode: Int?
    public let error: String?

    public init(
        subscriptionId: String,
        eventId: String,
        status: MCPEventDeliveryStatus,
        attempts: Int,
        statusCode: Int? = nil,
        error: String? = nil
    ) {
        self.subscriptionId = subscriptionId
        self.eventId = eventId
        self.status = status
        self.attempts = attempts
        self.statusCode = statusCode
        self.error = error
    }
}

/// The part of a webhook response the engine looks at.
public struct MCPWebhookResponse: Sendable, Equatable {
    public let statusCode: Int
    /// Parsed `Retry-After`, in seconds.
    public let retryAfter: TimeInterval?
    /// The start of the response body; only read for callback verification,
    /// `nil` for head-only delivery POSTs.
    public let body: Data?

    public init(statusCode: Int, retryAfter: TimeInterval? = nil, body: Data? = nil) {
        self.statusCode = statusCode
        self.retryAfter = retryAfter
        self.body = body
    }
}

/// Tunables of webhook delivery. Defaults are safe: HTTPS only, public addresses
/// only, a 10 s timeout and four attempts.
public struct MCPEventDeliveryConfiguration: Sendable {
    public var urlPolicy: WebhookURLPolicy
    public var resolver: WebhookURLPolicy.Resolver
    public var transport: any MCPWebhookTransport
    /// Total tries per delivery, the first included.
    public var maxAttempts: Int
    public var initialBackoff: TimeInterval
    public var maxBackoff: TimeInterval
    /// The time limit of one whole request in seconds, `.infinity` for none. A
    /// limit of 0 or less fails every request.
    public var timeout: TimeInterval
    /// Largest accepted body; bigger occurrences are refused by `emit` (receivers answer 413).
    public var maxBodyBytes: Int
    /// Deliveries of one `emit` running at once.
    public var maxConcurrentDeliveries: Int
    /// Exhausted transient failures after which a subscription is auto-disabled.
    public var disableAfterConsecutiveFailures: Int
    /// How long a successful callback verification of one (principal, callback URL)
    /// pair is remembered, so `events/subscribe` refreshes skip the challenge.
    public var verificationCacheTTL: TimeInterval
    /// Most verified (principal, callback URL) pairs remembered; the oldest go first.
    public var verificationCacheMaxEntries: Int
    /// Scales each generated exponential backoff; defaults to a random factor in 0.5...1.
    public var jitter: @Sendable () -> Double
    /// Delay between attempts; must propagate `CancellationError` so a cancelled
    /// `emit` stops retrying instead of sleeping through the backoff.
    public var sleep: @Sendable (TimeInterval) async throws -> Void
    public var now: @Sendable () -> Date

    public init(
        urlPolicy: WebhookURLPolicy = WebhookURLPolicy(),
        resolver: @escaping WebhookURLPolicy.Resolver = WebhookURLPolicy.systemResolver,
        transport: any MCPWebhookTransport = URLSessionWebhookTransport(),
        maxAttempts: Int = 4,
        initialBackoff: TimeInterval = 1,
        maxBackoff: TimeInterval = 60,
        timeout: TimeInterval = 10,
        maxBodyBytes: Int = 256 * 1024,
        maxConcurrentDeliveries: Int = 16,
        disableAfterConsecutiveFailures: Int = 3,
        verificationCacheTTL: TimeInterval = 3600,
        verificationCacheMaxEntries: Int = 1024,
        jitter: @escaping @Sendable () -> Double = { Double.random(in: 0.5...1) },
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = {
            try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000))
        },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.urlPolicy = urlPolicy
        self.resolver = resolver
        self.transport = transport
        self.maxAttempts = max(1, maxAttempts)
        self.initialBackoff = initialBackoff
        self.maxBackoff = maxBackoff
        self.timeout = timeout
        self.maxBodyBytes = maxBodyBytes
        self.maxConcurrentDeliveries = max(1, maxConcurrentDeliveries)
        self.disableAfterConsecutiveFailures = max(1, disableAfterConsecutiveFailures)
        self.verificationCacheTTL = max(0, verificationCacheTTL)
        self.verificationCacheMaxEntries = max(0, verificationCacheMaxEntries)
        self.jitter = jitter
        self.sleep = sleep
        self.now = now
    }
}

/// Delivers one occurrence to one subscription.
enum MCPEventDeliveryEngine {
    static let subscriptionIdHeader = "X-MCP-Subscription-Id"

    /// How a response status is treated.
    private enum Disposition { case delivered, retry, rejected }

    private static func disposition(of statusCode: Int) -> Disposition {
        switch statusCode {
        case 200..<300: return .delivered
        // 410 and 413 are explicit "do not retry"; the subscription stays intact.
        case 410, 413: return .rejected
        case 408, 425, 429, 500..<600: return .retry
        default: return .rejected
        }
    }

    // Retry, activity recheck, cancellation and outcome recording live together here.
    // swiftlint:disable:next cyclomatic_complexity function_body_length
    static func deliver(
        eventId: String,
        body: Data,
        to subscription: MCPEventSubscription,
        store: any MCPEventSubscriptionStore,
        configuration: MCPEventDeliveryConfiguration
    ) async throws -> MCPEventDeliveryOutcome {
        // One independent message per subscription delivery, retained across retries.
        let messageId = "msg_" + UUID().uuidString.lowercased()

        func outcome(
            _ status: MCPEventDeliveryStatus, _ attempts: Int, _ code: Int? = nil, _ error: String? = nil
        ) -> MCPEventDeliveryOutcome {
            MCPEventDeliveryOutcome(
                subscriptionId: subscription.id, eventId: eventId,
                status: status, attempts: attempts, statusCode: code, error: error
            )
        }

        var lastStatus: Int?
        var lastError = "no attempt made"
        for attempt in 1...configuration.maxAttempts {
            try Task.checkCancellation()

            // Revoke, unsubscribe, expiry or auto-disable can land while queued.
            guard let current = try await store.subscription(id: subscription.id, now: configuration.now()),
                  current.isDeliverable(at: configuration.now()) else {
                return outcome(.failed, attempt - 1, lastStatus, "subscription inactive")
            }

            guard let url = URL(string: current.url) else {
                return outcome(.failed, attempt - 1, nil, "invalid URL")
            }

            var retryAfter: TimeInterval?
            let transport: any MCPWebhookTransport
            do {
                transport = try await configuration.transport.admitted(url: url, timeout: configuration.timeout)
            } catch is MCPWebhookAdmissionError {
                return outcome(.failed, attempt - 1, nil, "local session capacity unavailable")
            }
            do {
                // Re-vetted on every attempt: DNS answers can change between retries.
                _ = try await configuration.urlPolicy.validate(current.url, resolver: configuration.resolver)
            } catch {
                let result = outcome(.failed, attempt - 1, lastStatus, "URL rejected: \(error)")
                await record(result, store: store, configuration: configuration)
                return result
            }

            // Activity can change while awaiting DNS validation, before the POST starts.
            guard let latest = try await store.subscription(id: subscription.id, now: configuration.now()),
                  latest.isDeliverable(at: configuration.now()) else {
                return outcome(.failed, attempt - 1, lastStatus, "subscription inactive")
            }
            guard let signer = try? WebhookSigner(secret: latest.secret) else {
                return outcome(.failed, attempt - 1, nil, "invalid signing secret")
            }

            // Sign only after the final asynchronous check so the replay timestamp is fresh.
            let headers = signedHeaders(
                signer: signer, messageId: messageId, body: body,
                subscriptionId: latest.id, configuration: configuration
            )

            do {
                try Task.checkCancellation()
                let response = try await transport.post(
                    url: url, headers: headers, body: body, timeout: configuration.timeout
                )
                lastStatus = response.statusCode
                lastError = "HTTP \(response.statusCode)"
                switch disposition(of: response.statusCode) {
                case .delivered:
                    let result = outcome(.delivered, attempt, response.statusCode)
                    await record(result, store: store, configuration: configuration)
                    return result
                case .rejected:
                    let result = outcome(.rejected, attempt, response.statusCode, lastError)
                    await record(result, store: store, configuration: configuration)
                    return result
                case .retry: retryAfter = response.retryAfter
                }
            } catch is MCPWebhookAdmissionError {
                return outcome(.failed, attempt - 1, nil, "local session capacity unavailable")
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if Task.isCancelled { throw CancellationError() }
                lastStatus = nil
                lastError = "\(error)"
            }

            if attempt < configuration.maxAttempts {
                // Cap only the generated exponential backoff; honor Retry-After fully.
                let backoff = min(
                    configuration.maxBackoff,
                    configuration.initialBackoff * pow(2, Double(attempt - 1))
                ) * configuration.jitter()
                let delay = max(backoff, retryAfter ?? 0)
                try await configuration.sleep(delay)
                // Custom sleeps may ignore cancellation; always recheck before retrying.
                try Task.checkCancellation()
            }
        }
        let result = outcome(.failed, configuration.maxAttempts, lastStatus, lastError)
        await record(result, store: store, configuration: configuration)
        return result
    }

    /// Standard Webhooks signature headers plus the subscription id, signed now.
    static func signedHeaders(
        signer: WebhookSigner,
        messageId: String,
        body: Data,
        subscriptionId: String,
        configuration: MCPEventDeliveryConfiguration
    ) -> [String: String] {
        var headers = signer.headers(
            id: messageId, timestamp: Int(configuration.now().timeIntervalSince1970), body: body
        )
        headers[subscriptionIdHeader] = subscriptionId
        headers["Content-Type"] = "application/json"
        return headers
    }

    private static func record(
        _ outcome: MCPEventDeliveryOutcome,
        store: any MCPEventSubscriptionStore,
        configuration: MCPEventDeliveryConfiguration
    ) async {
        let update: MCPEventSubscriptionDeliveryUpdate
        switch outcome.status {
        case .delivered: update = .delivered
        case .rejected: update = .rejected(error: outcome.error)
        case .failed: update = .failed(error: outcome.error)
        }
        _ = try? await store.applyDeliveryOutcome(
            id: outcome.subscriptionId,
            update: update,
            now: configuration.now(),
            disableAfterConsecutiveFailures: configuration.disableAfterConsecutiveFailures
        )
    }
}

extension MCPEventProviding {
    /// Publishes a Void event with an empty object payload.
    @discardableResult
    public func emit(
        _ name: String,
        _ payload: Void = (),
        eventId: String? = nil,
        attributes: JSONValue? = nil
    ) async throws -> [MCPEventDeliveryOutcome] {
        try await emit(name, JSONValue.object([:]), eventId: eventId, attributes: attributes)
    }

    /// Publishes an event: records it in ``eventLog`` for `events/poll`, then
    /// delivers it to every matching webhook subscription.
    ///
    /// The payload is encoded, checked against the event's `payloadSchema`,
    /// appended to the log (which assigns its cursor), serialized once and sent,
    /// signed, to each active subscription whose filter matches. The call returns
    /// when every delivery has finished, retries included (up to `maxAttempts`
    /// with backoff), so wrap it in a `Task` where that wait is unwanted.
    /// Top-level `nil` optionals and JSON `null` are rejected before recording.
    ///
    /// - Parameters:
    ///   - eventId: Stable occurrence id; generated when omitted. Independent of the
    ///     per-delivery `webhook-id` used for receiver deduplication.
    ///     Pass the upstream's own id so repeated surfacing of one event collapses.
    ///   - attributes: Values subscriber filters match; defaults to the object wire payload
    ///     (`value` for scalars, `items` for arrays, `{}` for Void). Explicit values replace that default.
    /// - Returns: One outcome per matched subscription.
    @discardableResult
    public func emit<Payload: Encodable>(
        _ name: String,
        _ payload: Payload,
        eventId: String? = nil,
        attributes: JSONValue? = nil
    ) async throws -> [MCPEventDeliveryOutcome] {
        let configuration = eventDeliveryConfiguration
        let now = configuration.now()
        let unrecorded = try await makeEventOccurrence(name, payload, eventId: eventId, now: now)

        let bodyEncoder = JSONEncoder()
        bodyEncoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        // Refuse before recording where possible, so a rejected emit leaves no
        // trace in the log; the head cursor stands in for the one to be assigned.
        let estimate = MCPEventOccurrence(
            eventId: unrecorded.eventId, name: unrecorded.name, timestamp: unrecorded.timestamp,
            data: unrecorded.data, cursor: try await eventLog.head(name: name), meta: unrecorded.meta
        )
        let estimatedSize = try bodyEncoder.encode(estimate).count
        guard estimatedSize <= configuration.maxBodyBytes else {
            throw MCPEventEmitError.payloadTooLarge(estimatedSize)
        }

        let occurrence = try await recordEventOccurrence(unrecorded, attributes: attributes, now: now)
        let id = occurrence.eventId
        let body = try bodyEncoder.encode(occurrence)
        // The limit is hard: a longer assigned cursor still stops webhook delivery
        // (the occurrence stays in the log for pollers).
        guard body.count <= configuration.maxBodyBytes else { throw MCPEventEmitError.payloadTooLarge(body.count) }

        let store = eventSubscriptionStore
        _ = try await store.purgeExpired(now: now)
        let attributes = attributes ?? occurrence.data
        let targets = try await store.subscriptions(principal: nil, now: now).filter {
            $0.name == name && $0.isDeliveryActive && Self.filter($0.arguments, matches: attributes)
        }

        return try await withThrowingTaskGroup(of: MCPEventDeliveryOutcome.self) { group in
            var outcomes: [MCPEventDeliveryOutcome] = []
            var running = 0
            for subscription in targets {
                try Task.checkCancellation()
                if running >= configuration.maxConcurrentDeliveries, let outcome = try await group.next() {
                    outcomes.append(outcome)
                    running -= 1
                }
                group.addTask {
                    try await MCPEventDeliveryEngine.deliver(
                        eventId: id, body: body, to: subscription, store: store, configuration: configuration
                    )
                }
                running += 1
            }
            while let outcome = try await group.next() { outcomes.append(outcome) }
            return outcomes.sorted { $0.subscriptionId < $1.subscriptionId }
        }
    }
}
#endif
