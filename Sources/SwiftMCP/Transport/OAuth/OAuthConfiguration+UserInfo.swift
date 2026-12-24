//
//  OAuthConfiguration+UserInfo.swift
//  SwiftMCP
//
//  Asks the issuer whose token it is.
//

#if Server
import SwiftCross

extension OAuthConfiguration {
    /// Fetch user information from the OAuth provider using the access token.
    ///
    /// Only with ``Mode/proxy``, whose issuer is an OpenID Connect provider serving
    /// `{issuer}/userinfo`. With ``Mode/externalAuthorizationServer`` the issuer may be a
    /// pure OAuth authorization server without one, so this returns `nil` without a request.
    /// - Parameter token: The access token to use for the request
    /// - Returns: User information as a UserInfo struct, or nil in external mode, if the request
    ///   fails, or if it is not complete within ``validationTimeLimit``
    public func fetchUserInfo(token: String) async -> UserInfo? {
        try? await requestUserInfo(token: token)
    }

    /// Fetches user information like ``fetchUserInfo(token:)``, telling an issuer that has none
    /// for this token (`nil`) from one that did not answer the question. Only that throws, and
    /// only then is it worth asking again.
    internal func requestUserInfo(token: String) async throws -> UserInfo? {
        // A pure OAuth resource server does not assume an OIDC userinfo endpoint.
        guard mode == .proxy else { return nil }

        // The standard OIDC endpoint
        var request = URLRequest(url: issuer.appendingPathComponent("userinfo"))
        request.httpMethod = "GET"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        // A cached answer can be the one for another user's token: the URL is the same.
        request.cachePolicy = .reloadIgnoringLocalCacheData

        let (data, response) = try await URLSession.shared.data(for: request, timeLimit: validationTimeLimit)
        guard let status = (response as? HTTPURLResponse)?.statusCode,
              status < 500, status != 408, status != 429 else {
            throw URLError(.badServerResponse)
        }
        guard status == 200 else { return nil }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(UserInfo.self, from: data)
    }
}
#endif
