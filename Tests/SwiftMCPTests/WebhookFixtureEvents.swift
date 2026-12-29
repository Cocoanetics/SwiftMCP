#if Server
import Foundation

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
}
#endif
