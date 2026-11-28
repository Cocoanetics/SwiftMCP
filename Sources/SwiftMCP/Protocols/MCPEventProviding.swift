import Foundation

/// Protocol for servers that declare event types (`@MCPEvent`) to clients.
public protocol MCPEventProviding {
    /// Metadata for all declared events, including `@MCPExtension` contributions.
    ///
    /// Not declared `nonisolated` so actor-backed conformers can satisfy this
    /// requirement with an actor-isolated property.
    var mcpEventMetadata: [MCPEventMetadata] { get async }

    /// Where `events/subscribe` subscriptions are kept. Defaults to an
    /// in-memory store private to this server; return an ``MCPFileEventSubscriptionStore`` to persist.
    var eventSubscriptionStore: any MCPEventSubscriptionStore { get }

    /// Longest lifetime granted to a subscription, and the one used when the
    /// subscriber suggests none. Subscribers must refresh before it lapses.
    var eventSubscriptionMaxTTL: TimeInterval { get }

    /// Where every emitted occurrence is recorded for `events/poll` replay.
    /// Defaults to an ``MCPRingBufferEventLog`` private to this server; return a
    /// durable log to serve cursors that survive restarts.
    var eventLog: any MCPEventLog { get }

    /// Delay recommended to pollers between `events/poll` requests (`nextPollMs`).
    var eventPollInterval: TimeInterval { get }

    /// Most occurrences one `events/poll` returns, whatever `maxEvents` asks for.
    var eventPollMaxEvents: Int { get }

    #if Server
    /// URL policy, transport and retry limits used by ``emit(_:_:eventId:attributes:)``.
    /// Defaults to HTTPS-only delivery to public addresses.
    var eventDeliveryConfiguration: MCPEventDeliveryConfiguration { get }
    #endif
}

extension MCPEventProviding {
    public var eventSubscriptionStore: any MCPEventSubscriptionStore {
        MCPDefaultEventStoreRegistry.shared.store(for: self)
    }

    public var eventSubscriptionMaxTTL: TimeInterval { 3600 }

    public var eventLog: any MCPEventLog {
        MCPDefaultEventStoreRegistry.shared.log(for: self)
    }

    public var eventPollInterval: TimeInterval { 1 }

    public var eventPollMaxEvents: Int { 100 }

    #if Server
    public var eventDeliveryConfiguration: MCPEventDeliveryConfiguration { MCPEventDeliveryConfiguration() }
    #endif

    public var mcpEventMetadata: [MCPEventMetadata] {
        get async { [] }
    }
}
