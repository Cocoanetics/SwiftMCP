//
//  Session+UserInfo.swift
//  SwiftMCP
//
//  What a session knows about the user its access token speaks for.
//

#if Server
import Foundation

extension Session {
    /// The time between two requests for user info that the issuer has not answered.
    private static let userInfoRetryInterval: TimeInterval = 60

    /// Update the subject OAuth validation named for the stored access token.
    internal func setAccessTokenSubject(_ subject: String?) {
        accessTokenSubject = subject
    }

    /// Notes that the issuer is about to be asked for the user info of `token`. Until it has
    /// answered (``setUserInfo(_:answeredFor:)``), a later request may ask again.
    ///
    /// Only for a token that OAuth accepted: a credential the server's own handler accepted
    /// must not get to the issuer.
    internal func beginUserInfoRequest(for token: String, now: Date = Date()) {
        userInfoRetry = (token, now.addingTimeInterval(Self.userInfoRetryInterval))
    }

    /// The token to ask the issuer again with, for one request in a minute. `nil` if nothing is
    /// missing, it is too early, or the session no longer holds that token or it has expired.
    internal func tokenForUserInfoRetry(now: Date = Date()) -> String? {
        guard userInfo == nil, let retry = userInfoRetry, retry.date <= now,
              retry.token == accessToken, now < accessTokenExpiry ?? .distantFuture else {
            return nil
        }
        beginUserInfoRequest(for: retry.token, now: now)
        return retry.token
    }

    /// Stores the issuer's answer, `nil` if it has no user info for `token`. Either way there is
    /// no reason to ask again.
    internal func setUserInfo(_ info: UserInfo?, answeredFor token: String) {
        if let info { userInfo = info }
        if userInfoRetry?.token == token { userInfoRetry = nil }
    }

    /// Asks for user info that is still missing with the refreshed `token` from now on.
    internal func continueUserInfoRetry(with token: String) {
        userInfoRetry?.token = token
    }
}
#endif
