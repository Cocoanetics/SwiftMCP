//
//  LogRedaction.swift
//  SwiftMCP
//
//  How the library logs what would let a reader of the log act as a client: session IDs,
//  URLs, and messages with an access token in them.
//

import Foundation

extension UUID {
    /// A session ID as the log shows it: its first eight characters. They find the other
    /// lines of the same session, but nobody can send a request in it with them.
    var abbreviated: String { String(uuidString.prefix(8)) }
}

extension String {
    /// What the log shows in place of a secret.
    static let redacted = "<redacted>"

    /// This URL or request target as the log shows it: without its query and fragment,
    /// which can hold an authorization code, a token or an API key, and with the session ID
    /// in the path of a legacy message endpoint abbreviated. The query of a URL within the
    /// path, where its `?` is percent-encoded, goes as well.
    var redactedURL: String {
        abbreviatingMessageEndpoint.replacingOccurrences(
            of: "(?s)([?#]|%3[Ff]|%23).*", with: "$1" + .redacted, options: .regularExpression)
    }

    /// This text of a JSON-RPC message or an SSE event as the log shows it: without the
    /// access token that a client can send in `_meta`, and with the session ID in the URL
    /// of a legacy message endpoint abbreviated.
    ///
    /// Only for a text with nothing missing at its start or in between. The rest of a token
    /// whose key is missing looks like any other text.
    var redactedMessage: String {
        abbreviatingMessageEndpoint.replacingOccurrences(
            of: #"(?s)("\#(Self.accessTokenKey)"\s*:\s*")[^"\\]*(?:\\.[^"\\]*)*"#, with: "$1" + .redacted,
            options: .regularExpression)
    }

    /// Matches `accessToken` as a key in JSON. There each character can also be written as an
    /// escape, such as `\u0054` for the `T`.
    private static let accessTokenKey = "accessToken".unicodeScalars
        .map { #"(?:\#($0)|\\u00(?i:\#(String($0.value, radix: 16))))"# }.joined()

    /// `/messages/<session ID>` with only the first eight characters of the ID. The endpoint
    /// also takes an ID with percent-encoded characters, and more than one slash before it.
    private var abbreviatingMessageEndpoint: String {
        let slash = "(?:/|%2[Ff])", digit = "(?:[0-9A-Fa-f]|%[346][0-9A-Fa-f])", hyphen = "(?:-|%2[Dd])"
        return replacingOccurrences(
            of: "(\(slash)messages\(slash)+\(digit){8})\(hyphen)(?:\(digit)|\(hyphen)){27}", with: "$1",
            options: .regularExpression)
    }
}
