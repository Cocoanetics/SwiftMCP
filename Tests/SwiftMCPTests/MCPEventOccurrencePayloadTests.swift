#if Client
import Foundation
import Testing
import SwiftMCP

@Suite("Event occurrence payloads")
struct MCPEventOccurrencePayloadTests {
    private struct Outcome: Decodable, Equatable {
        let project: String
        let success: Bool
    }

    private struct Count: Decodable, Equatable {
        let count: Int
    }

    private struct Value: Decodable, Equatable {
        let value: String
    }

    private struct Items: Decodable, Equatable {
        let items: [Int]
    }

    private func occurrence(_ data: String) throws -> MCPEventOccurrence {
        let json = """
        {"eventId":"e1","name":"fixture","timestamp":"2026-11-29T08:00:00Z","data":\(data)}
        """
        return try JSONDecoder().decode(MCPEventOccurrence.self, from: Data(json.utf8))
    }

    @Test("Wrapped scalars and arrays use the JSONValue decoder")
    func wrappedScalarAndArrayPayloadsDecode() throws {
        #expect(try occurrence(#"{"value":"hello"}"#).payload(as: String.self) == "hello")
        #expect(try occurrence(#"{"value":42}"#).payload(as: Int.self) == 42)
        #expect(try occurrence(#"{"value":true}"#).payload(as: Bool.self))
        #expect(try occurrence(#"{"items":[1,2,3]}"#).payload(as: [Int].self) == [1, 2, 3])
        #expect(try occurrence(#"{"readings":[4,5]}"#).payload(as: [Int].self) == [4, 5])
        #expect(try occurrence(#"{"value":null}"#).payload(as: Int?.self) == nil)
    }

    @Test("Objects retain arbitrary, value and items properties")
    func objectPayloadsDecode() throws {
        let object = try occurrence(#"{"project":"SwiftMCP","success":true}"#)
        #expect(try object.payload(as: Outcome.self) == Outcome(project: "SwiftMCP", success: true))
        #expect(try occurrence(#"{"count":7}"#).payload(as: Count.self) == Count(count: 7))
        #expect(try occurrence(#"{"value":"hello"}"#).payload(as: Value.self) == Value(value: "hello"))
        #expect(try occurrence(#"{"items":[1,2]}"#).payload(as: Items.self) == Items(items: [1, 2]))
    }

    @Test("Direct decoding wins even when the sole member also decodes")
    func directDecodePrecedesSingleKeyUnwrap() throws {
        let event = try occurrence(#"{"value":"hello"}"#)
        // JSONValue accepts both the complete object and its sole member.
        #expect(try event.data["value"]?.decoded(JSONValue.self) == .string("hello"))
        #expect(try event.payload(as: JSONValue.self) == .object(["value": .string("hello")]))
    }

    @Test("Void has an explicit overload and ignores the payload shape")
    func voidPayloadReturnsUnit() throws {
        for json in ["{}", "null", #"{"value":null}"#, "42", "[1,2]"] {
            let event = try occurrence(json)
            let original = event.data
            let unit: Void = try event.payload(as: Void.self)
            #expect(unit == ())
            #expect(event.data == original)
        }
    }

    @Test("Incoming legacy scalars, arrays and null remain raw and decode")
    func legacyIncomingDataStaysRaw() throws {
        let string = try occurrence(#""hello""#)
        #expect(string.data == .string("hello"))
        #expect(try string.payload(as: String.self) == "hello")
        let integer = try occurrence("42")
        #expect(integer.data == .integer(42))
        #expect(try integer.payload(as: Int.self) == 42)
        let boolean = try occurrence("false")
        #expect(boolean.data == .bool(false))
        #expect(try boolean.payload(as: Bool.self) == false)
        let array = try occurrence("[1,2]")
        #expect(array.data == .array([.integer(1), .integer(2)]))
        #expect(try array.payload(as: [Int].self) == [1, 2])
        let null = try occurrence("null")
        #expect(null.data == .null)
        #expect(try null.payload(as: String?.self) == nil)
    }

    @Test("Dates with timezones and base64 data use JSONValue configuration")
    func configuredDateAndDataDecode() throws {
        let date = try occurrence(#"{"value":"2026-11-29T09:30:00+01:00"}"#)
        let expected = try #require(ISO8601DateFormatter().date(from: "2026-11-29T08:30:00Z"))
        #expect(try date.payload(as: Date.self) == expected)
        let data = try occurrence(#"{"value":"SGVsbG8="}"#)
        #expect(try data.payload(as: Data.self) == Data("Hello".utf8))
    }

    @Test("Successful and failing access leave the original data unchanged")
    func payloadAccessPreservesData() throws {
        let event = try occurrence(#"{"items":[1,2]}"#)
        let original = event.data
        #expect(try event.payload(as: [Int].self) == [1, 2])
        #expect(event.data == original)
        #expect(try event.payload(as: Items.self) == Items(items: [1, 2]))
        #expect(event.data == original)
        #expect(throws: DecodingError.self) { try event.payload(as: Bool.self) }
        #expect(event.data == original)
    }

    @Test("Failed unwrapping preserves the direct decoding error and context")
    func failedUnwrapPreservesOriginalError() throws {
        let event = try occurrence(#"{"value":{"count":"wrong"}}"#)
        let original = event.data
        let directError = try #require(throws: DecodingError.self) {
            try event.data.decoded(Count.self)
        }
        let accessorError = try #require(throws: DecodingError.self) {
            try event.payload(as: Count.self)
        }
        guard case .keyNotFound(let directKey, let directContext) = directError,
              case .keyNotFound(let accessorKey, let accessorContext) = accessorError else {
            Issue.record("Expected the original missing count error, rather than the unwrap's type mismatch")
            return
        }
        #expect(directKey.stringValue == "count")
        #expect(accessorKey.stringValue == directKey.stringValue)
        #expect(accessorContext.codingPath.map(\.stringValue) == directContext.codingPath.map(\.stringValue))
        #expect(accessorContext.debugDescription == directContext.debugDescription)
        #expect(event.data == original)
    }
}
#endif
