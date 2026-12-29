#if Server
import Foundation
import Testing

struct WebhookFixtureEvent: Decodable {
    let event: String
    let connection: String
    let token: String
}

enum WebhookFixtureEvents {
    /// Frame bytes before decoding: Windows text newlines and a partially
    /// written final UTF-8 character must not hide earlier complete records.
    static func decode(_ data: Data) -> [WebhookFixtureEvent] {
        data.split(separator: 0x0A, omittingEmptySubsequences: false).dropLast().compactMap {
            try? JSONDecoder().decode(WebhookFixtureEvent.self, from: Data($0))
        }
    }

    /// Keep diagnostic formatting compiled on every test platform too.
    static func diagnostic(_ data: Data) -> Comment {
        let count = decode(data).count
        let lfCount = data.filter { $0 == 10 }.count
        let crCount = data.filter { $0 == 13 }.count
        return "Fixture events: bytes=\(data.count), decoded=\(count), LF=\(lfCount), CR=\(crCount)"
    }
}
#endif
