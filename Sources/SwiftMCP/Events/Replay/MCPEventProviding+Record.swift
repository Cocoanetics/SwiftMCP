//
//  MCPEventProviding+Record.swift
//  SwiftMCP
//
//  Builds an occurrence from an emitted payload and records it in the replay
//  log. Shared by every build, so `events/poll` works without the Server trait.
//

import Foundation

/// Why `emit` refused an occurrence.
public enum MCPEventEmitError: Error, Equatable, Sendable, CustomStringConvertible {
    case unknownEvent(String)
    case invalidPayload(String)
    case payloadTooLarge(Int)

    public var description: String {
        switch self {
        case .unknownEvent(let name): return "Unknown event: \(name)"
        case .invalidPayload(let reason): return "Payload does not match the event's payloadSchema: \(reason)"
        case .payloadTooLarge(let size): return "Event body of \(size) bytes exceeds the delivery limit"
        }
    }
}

extension MCPEventProviding {
    /// Encodes `payload`, checks it against the event's `payloadSchema` and
    /// builds the occurrence, not yet recorded (no cursor).
    func makeEventOccurrence<Payload: Encodable>(
        _ name: String,
        _ payload: Payload,
        eventId: String?,
        now: Date
    ) async throws -> MCPEventOccurrence {
        guard let metadata = await mcpEventMetadata.first(where: { $0.name == name }) else {
            throw MCPEventEmitError.unknownEvent(name)
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data: JSONValue
        do {
            let encoded = try JSONDecoder().decode(JSONValue.self, from: encoder.encode(payload))
            data = try MCPEventPayload.normalizeAndValidate(
                encoded, against: metadata.descriptor.payloadSchema
            )
        } catch {
            throw MCPEventEmitError.invalidPayload("\(error)")
        }
        return MCPEventOccurrence(
            eventId: eventId ?? "evt_" + UUID().uuidString.lowercased(),
            name: name,
            timestamp: ISO8601DateFormatter().string(from: now),
            data: data
        )
    }

    /// Appends `occurrence` to ``eventLog``, fans it out to the live push streams
    /// and returns it with the log's cursor.
    func recordEventOccurrence(
        _ occurrence: MCPEventOccurrence,
        attributes: JSONValue?,
        now: Date
    ) async throws -> MCPEventOccurrence {
        let attributes = attributes ?? occurrence.data
        let registry = eventStreamRegistry
        // Held from the append through the fan-out: concurrent emits reach the
        // streams in the order the log assigned their cursors.
        await registry.publishLock.acquire()
        let cursor: String
        do {
            cursor = try await eventLog.append(occurrence, attributes: attributes, at: now)
        } catch {
            await registry.publishLock.release()
            throw error
        }
        let recorded = MCPEventOccurrence(
            eventId: occurrence.eventId,
            name: occurrence.name,
            timestamp: occurrence.timestamp,
            data: occurrence.data,
            cursor: cursor,
            meta: occurrence.meta
        )
        await registry.publish(MCPEventLogRecord(occurrence: recorded, attributes: attributes, date: now))
        await registry.publishLock.release()
        return recorded
    }
}

#if !Server
extension MCPEventProviding {
    /// Records a Void event with an empty object payload.
    @discardableResult
    public func emit(
        _ name: String,
        _ payload: Void = (),
        eventId: String? = nil,
        attributes: JSONValue? = nil
    ) async throws -> MCPEventOccurrence {
        try await emit(name, JSONValue.object([:]), eventId: eventId, attributes: attributes)
    }

    /// Records an occurrence in ``eventLog`` for `events/poll`.
    ///
    /// Webhook delivery needs the `Server` trait; without it the occurrence is
    /// only recorded.
    /// Top-level `nil` optionals and JSON `null` are rejected before recording.
    ///
    /// - Parameters:
    ///   - eventId: Stable id used for deduplication; generated when omitted.
    ///   - attributes: Values subscriber filters match; defaults to the object wire payload
    ///     (`value` for scalars, `items` for arrays, `{}` for Void). Explicit values replace that default.
    /// - Returns: The recorded occurrence, carrying its cursor.
    @discardableResult
    public func emit<Payload: Encodable>(
        _ name: String,
        _ payload: Payload,
        eventId: String? = nil,
        attributes: JSONValue? = nil
    ) async throws -> MCPEventOccurrence {
        let now = Date()
        let occurrence = try await makeEventOccurrence(name, payload, eventId: eventId, now: now)
        return try await recordEventOccurrence(occurrence, attributes: attributes, now: now)
    }
}
#endif
