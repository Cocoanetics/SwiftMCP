//
//  LogRedaction.swift
//  SwiftMCP
//
//  How the library logs what would let a reader of the log act as a client: session IDs,
//  URLs, errors that name a URL, and messages with an access token in them.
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
    /// which can hold an authorization code, a token or an API key, without a user name and
    /// password, and with the session ID in the path of a legacy message endpoint abbreviated.
    /// The same parts of a URL within the path, where they are percent-encoded, go as well.
    var redactedURL: String {
        abbreviatingMessageEndpoint
            .replacingOccurrences(
                of: "(?s)([?#]|%3[Ff]|%23).*", with: "$1" + .redacted, options: .regularExpression)
            .replacingOccurrences(of: #"//[^/\s]*@"#, with: "//", options: .regularExpression)
            .replacingOccurrences(
                of: #"(%2[Ff]%2[Ff])(?:(?!%2[Ff])[^/\s])*(?:@|%40)"#, with: "$1", options: .regularExpression)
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

    /// The session ID that another server chose, as the log shows it: its first eight characters,
    /// or nothing if these would be more than half of it.
    var abbreviatedSessionID: String {
        UUID(uuidString: self) != nil || count >= 16 ? String(prefix(8)) : .redacted
    }

    /// This text with each of `sessionIDs` as the log shows it.
    func abbreviating(sessionIDs: String?...) -> String {
        sessionIDs.compactMap(\.self).reduce(self) { text, sessionID in
            text.replacingOccurrences(
                of: sessionID, with: sessionID.abbreviatedSessionID, options: .caseInsensitive)
        }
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

extension Error {
    /// This error as the log shows it. The description of a `URLError` contains the whole URL
    /// of the request that failed, so of that one only what `redactedURL` leaves.
    var redactedDescription: String {
        // Off Apple platforms an `NSError` of that domain is not a `URLError`.
        let bridged = ((self as Any) as? NSError).flatMap { $0.domain == NSURLErrorDomain ? $0 : nil }
        guard let error = self as? URLError ?? bridged.map({ URLError(_nsError: $0) }) else {
            return String(describing: self)
        }
        let url = error.failingURL.map { ", \($0.absoluteString.redactedURL)" } ?? ""
        return "\(error.localizedDescription) (URLError \(error.code.rawValue)\(url))"
    }
}
