#if Client
import Foundation
import Testing
@testable import SwiftMCP

@Suite("events/poll and events/stream wire models")
struct EventsPollWireModelTests {
    @Test("EventsPollParams sends an explicit null cursor and decodes absent or null as nil")
    func pollParamsNullCursor() throws {
        let params = EventsPollParams(name: "email.received", arguments: .object(["from": .string("a")]))
        let encoded = try JSONValue(encoding: params)
        #expect(encoded["cursor"] == .null)
        #expect(encoded["maxAgeMs"] == nil)
        #expect(try encoded.decoded(EventsPollParams.self) == params)

        let absent = try JSONDecoder().decode(
            EventsPollParams.self, from: Data(#"{"name":"e","arguments":{}}"#.utf8)
        )
        let explicit = try JSONDecoder().decode(
            EventsPollParams.self,
            from: Data(#"{"name":"e","arguments":{},"cursor":null,"maxAgeMs":300000,"maxEvents":50}"#.utf8)
        )
        #expect(absent.cursor == nil)
        #expect(explicit.cursor == nil)
        #expect(explicit.maxAgeMs == 300_000)
        #expect(explicit.maxEvents == 50)

        let resumed = EventsPollParams(name: "e", cursor: "c1", maxAgeMs: 1, maxEvents: 2)
        #expect(try JSONValue(encoding: resumed).decoded(EventsPollParams.self) == resumed)
    }

    @Test("EventsPollResult decodes the spec example and round-trips a null cursor")
    func pollResultDecoding() throws {
        let json = #"""
        {"resultType":"complete","events":[{"eventId":"evt_001","name":"email.received",
        "timestamp":"2026-02-19T15:30:00Z","data":{"messageId":"msg_xyz"}}],
        "cursor":"historyId_99842","truncated":false,"hasMore":false,"nextPollMs":30000}
        """#
        let result = try JSONDecoder().decode(EventsPollResult.self, from: Data(json.utf8))
        #expect(result.events.map(\.eventId) == ["evt_001"])
        #expect(result.events.first?.data["messageId"]?.stringValue == "msg_xyz")
        #expect(result.cursor == "historyId_99842")
        #expect(result.truncated == false)
        #expect(result.hasMore == false)
        #expect(result.nextPollMs == 30_000)
        #expect(result.resultType == "complete")

        let noReplay = EventsPollResult(events: [], cursor: nil, truncated: false, hasMore: false, nextPollMs: 1000)
        let encoded = try JSONValue(encoding: noReplay)
        #expect(encoded["cursor"] == .null)
        #expect(encoded["resultType"]?.stringValue == "complete")
        #expect(try encoded.decoded(EventsPollResult.self) == noReplay)
    }

    @Test("EventsStreamParams carries heartbeatMs and an explicit null cursor")
    func streamParams() throws {
        let params = EventsStreamParams(name: "e", cursor: nil, maxAgeMs: 300_000, heartbeatMs: 15_000)
        let encoded = try JSONValue(encoding: params)
        #expect(encoded["cursor"] == .null)
        #expect(encoded["heartbeatMs"]?.intValue == 15_000)
        #expect(try encoded.decoded(EventsStreamParams.self) == params)
    }

    @Test("notifications/events/* payloads decode the spec examples")
    func notificationPayloads() throws {
        let subscriptionId = MCPMetaKey.subscriptionId
        let active = try JSONDecoder().decode(EventsActiveNotificationParams.self, from: Data(
            #"{"cursor":"h1","truncated":false,"heartbeatMs":15000,"_meta":{"\#(subscriptionId)":1}}"#.utf8
        ))
        #expect(active == EventsActiveNotificationParams(
            cursor: "h1", truncated: false, heartbeatMs: 15_000, meta: [subscriptionId: .integer(1)]
        ))

        let event = try JSONDecoder().decode(EventsEventNotificationParams.self, from: Data(
            #"{"eventId":"e1","name":"n","timestamp":"t","data":{},"cursor":"h2","_meta":{"\#(subscriptionId)":1}}"#
                .utf8
        ))
        #expect(event.cursor == "h2")
        #expect(event.meta?[subscriptionId] == .integer(1))

        let heartbeat = try JSONDecoder().decode(EventsHeartbeatNotificationParams.self, from: Data(
            #"{"cursor":null,"_meta":{"\#(subscriptionId)":"s"}}"#.utf8
        ))
        #expect(heartbeat == EventsHeartbeatNotificationParams(cursor: nil, meta: [subscriptionId: .string("s")]))

        let terminatedJSON = #"{"error":{"code":-32024,"message":"Forbidden","data":{"reason":"Access revoked"}},"#
            + #""_meta":{"\#(subscriptionId)":1}}"#
        let terminated = try JSONDecoder().decode(
            EventsTerminatedNotificationParams.self, from: Data(terminatedJSON.utf8)
        )
        #expect(terminated.error.code == -32024)
        #expect(terminated.error.data?["reason"]?.stringValue == "Access revoked")

        let final = try JSONDecoder().decode(EventsStreamResult.self, from: Data(
            #"{"resultType":"complete","_meta":{"\#(subscriptionId)":1}}"#.utf8
        ))
        #expect(final.meta?[subscriptionId] == .integer(1))
        #expect(final.resultType == "complete")
        #expect(try JSONValue(encoding: EventsStreamResult())["resultType"]?.stringValue == "complete")
    }

    @Test("Method and notification names match SEP-3415")
    func names() {
        #expect(MCPEventsExtension.pollMethod == "events/poll")
        #expect(MCPEventsExtension.streamMethod == "events/stream")
        #expect(MCPEventsExtension.Notification.active == "notifications/events/active")
        #expect(MCPEventsExtension.Notification.event == "notifications/events/event")
        #expect(MCPEventsExtension.Notification.heartbeat == "notifications/events/heartbeat")
        #expect(MCPEventsExtension.Notification.error == "notifications/events/error")
        #expect(MCPEventsExtension.Notification.terminated == "notifications/events/terminated")
    }
}
#endif
