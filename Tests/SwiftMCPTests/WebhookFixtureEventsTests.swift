#if Server
import Foundation
import Testing

@Suite("Webhook fixture event framing", .tags(.unit))
struct WebhookFixtureEventsTests {
    private let record = #"{"event":"response","connection":"socket-1","token":"echo"}"#

    @Test("Two complete response records decode with either native newline format", arguments: ["\n", "\r\n"])
    func completeRecords(newline: String) {
        let events = WebhookFixtureEvents.decode(Data((record + newline + record + newline).utf8))
        #expect(events.count == 2)
        #expect(events.map(\.connection) == ["socket-1", "socket-1"])
        #expect(events.map(\.token) == ["echo", "echo"])
    }

    @Test("Decode complete LF and CRLF records before an unfinished UTF-8 write", arguments: ["\n", "\r\n"])
    func completePrefix(newline: String) {
        var data = Data((record + newline + record + newline).utf8)
        data.append(contentsOf: [0x7B, 0x22, 0xE2, 0x82]) // Incomplete UTF-8 in the next record.
        let events = WebhookFixtureEvents.decode(data)
        #expect(events.count == 2)
        #expect(events.allSatisfy { $0.event == "response" && $0.connection == "socket-1" && $0.token == "echo" })
    }

    @Test("A complete JSON value is visible only after its newline is committed")
    func waitsForNewline() {
        let data = Data((record + "\n" + record).utf8)
        #expect(WebhookFixtureEvents.decode(data).count == 1)
        #expect(WebhookFixtureEvents.decode(data + Data([0x0A])).count == 2)
    }
}
#endif
